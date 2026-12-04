import Foundation

/// GitHub Codespaces through GitHub's REST API with the signed-in account; the terminal is the official `gh` CLI
/// (`gh codespace ssh`) in the VM. Every action has its own state, shown on its codespace's row: one action never
/// waits for (or silently drops) another, and the classic VM clone has a state of its own as well.
@MainActor
public final class CodespacesService: ObservableObject {
    public static let shared = CodespacesService()

    @Published public private(set) var codespaces: [GitHubCodespace] = []
    @Published public private(set) var loading = false
    @Published public private(set) var listError = ""
    /// Non-empty while a codespace is being created.
    @Published public private(set) var creating = ""
    /// What is happening to a codespace right now (starting, opening its terminal…), by name.
    @Published public private(set) var activity: [String: String] = [:]
    /// The last failure of an action on a codespace, by name, until its next action.
    @Published public private(set) var rowError: [String: String] = [:]
    /// The sheet's banner (results of create / delete / terminal).
    @Published public var message = ""
    /// The classic VM clone (GitService's fallback) has its own state.
    @Published public private(set) var cloning = ""
    @Published public var cloneMessage = ""

    private init() {}

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("codespaces", text, level: level)
    }

    /// `label` names the call in the log (never the codespace or the repository).
    private func request(_ method: String, _ path: String, body: [String: Any]? = nil, label: String) async -> (status: Int, data: Data) {
        let token = GitHubAccountService.shared.activeToken
        guard !token.isEmpty, let url = URL(string: "https://api.github.com" + path) else { return (0, Data()) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        // GitHub answers with "Cache-Control: max-age=60": the shared cache then served a state up to a minute old
        // ("Đã dừng" for a codespace that was already running again). Every call asks GitHub.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
        if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        let started = Date()
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            log("\(label): no connection after \(String(format: "%.1f", Date().timeIntervalSince(started))) s", level: "warning")
            return (-1, Data())
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200...299).contains(status) && status != 304 {
            log("\(label): HTTP \(status)", level: "warning")
        }
        return (status, data)
    }

    private func json(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }

    private func explain(_ status: Int, _ data: Data) -> String {
        let detail = json(data)?["message"] as? String ?? ""
        switch status {
        case 0: return "Chưa đăng nhập GitHub: đăng nhập trong tab Git (Tài khoản GitHub) trước."
        case -1: return "Không kết nối được GitHub (kiểm tra mạng)."
        case 401: return "GitHub từ chối token (401): đăng nhập lại tài khoản GitHub."
        case 403, 404:
            return "GitHub từ chối (\(status)): token cần quyền “codespace” (token cổ điển: tích codespace; hoặc đăng nhập lại), và tài khoản còn hạn mức Codespaces. \(detail)"
        case 402: return "Tài khoản đã hết hạn mức Codespaces hoặc cần phương thức thanh toán. \(detail)"
        case 409: return "Codespace đang bận (đang dừng hoặc đang dựng): đợi một chút rồi thử lại."
        default: return "GitHub trả lỗi \(status). \(detail)"
        }
    }

    private func store(_ codespace: GitHubCodespace) {
        if let index = codespaces.firstIndex(where: { $0.name == codespace.name }) {
            codespaces[index] = codespace
        } else {
            codespaces.insert(codespace, at: 0)
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    public func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let result = await request("GET", "/user/codespaces?per_page=100", label: "list")
        if result.status == 200 {
            codespaces = GitHubCodespace.list(from: result.data)
            listError = ""
            loadedOnce = true
        } else {
            listError = explain(result.status, result.data)
        }
    }

    private func reload() async {
        let result = await request("GET", "/user/codespaces?per_page=100", label: "list")
        if result.status == 200 { codespaces = GitHubCodespace.list(from: result.data) }
    }

    /// The list was loaded at least once in this run (menus that list codespaces load it on first use).
    public private(set) var loadedOnce = false

    public func refreshIfNeeded() async {
        guard !loadedOnce, !loading, GitHubAccountService.shared.isSignedIn else { return }
        await refresh()
    }

    // MARK: - Codespaces in use (terminal tabs, the open project)

    public enum Presence: Equatable {
        case running
        case notRunning(String)
        case gone
        case unknown
    }

    /// The codespace's state right now (asked from GitHub, never cached).
    public func presence(of name: String) async -> Presence {
        let result = await request("GET", "/user/codespaces/\(name)", label: "state")
        if result.status == 404 {
            codespaces.removeAll { $0.name == name }
            return .gone
        }
        guard result.status == 200, let current = json(result.data).flatMap(GitHubCodespace.parse) else { return .unknown }
        store(current)
        return current.isRunning ? .running : .notRunning(current.stateLabel)
    }

    /// States in which a codespace's shells and files cannot be reached.
    private static let stoppedStates: Set<String> = ["Shutdown", "ShuttingDown", "Archived", "Failed", "Deleted", "Unavailable"]

    private var watchTask: Task<Void, Never>?
    private var lastInUseCheck = Date.distantPast

    private func namesInUse() -> Set<String> {
        var names = Set(AlpineTerminalManager.shared.sessions.compactMap(\.codespace))
        if let open = CodespaceWorkspaceService.shared.active?.name { names.insert(open) }
        return names
    }

    /// Codespaces with a terminal tab or the open project are checked every minute (and when the app comes back): one
    /// stopped elsewhere (idle timeout, github.com) frees its tabs and its project. Ends when none is in use.
    public func watchInUse() {
        guard watchTask == nil else { return }
        watchTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                if Task.isCancelled { break }
                if namesInUse().isEmpty { break }
                await checkInUse()
            }
            watchTask = nil
        }
    }

    /// One list request; codespaces in use that stopped or disappeared are let go.
    public func checkInUse() async {
        let names = namesInUse()
        guard !names.isEmpty, Date().timeIntervalSince(lastInUseCheck) > 10 else { return }
        lastInUseCheck = Date()
        let result = await request("GET", "/user/codespaces?per_page=100", label: "list")
        guard result.status == 200 else { return }
        codespaces = GitHubCodespace.list(from: result.data)
        loadedOnce = true
        for name in names {
            if let current = codespaces.first(where: { $0.name == name }) {
                if Self.stoppedStates.contains(current.state) { wentAway(name, deleted: false) }
            } else {
                wentAway(name, deleted: true)
            }
        }
    }

    /// Back in the app: a codespace may have stopped meanwhile.
    public func appBecameActive() {
        guard !namesInUse().isEmpty else { return }
        Task { await checkInUse() }
        watchInUse()
    }

    /// A codespace in use stopped or was deleted: the tabs in `closing` (those open when the user stopped it here) are
    /// closed, any other tab of it becomes a VM shell again, and its project stops syncing.
    private func wentAway(_ name: String, deleted: Bool, closing: Set<UUID> = []) {
        let terminals = AlpineTerminalManager.shared
        if !closing.isEmpty { terminals.close(ids: closing) }
        terminals.releaseTabs(ofCodespace: name)
        CodespaceWorkspaceService.shared.codespaceWentAway(name, deleted: deleted)
        log(deleted ? "in use: deleted" : "in use: stopped")
    }

    /// While the sheet is open: codespaces that are starting, stopping or being built are followed every five
    /// seconds, so their state changes without a tap. Ends when the calling task is cancelled.
    public func follow() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if !loading, codespaces.contains(where: \.isSettling) { await reload() }
        }
    }

    /// A machine type the repository can use (`GET /repos/{owner}/{repo}/codespaces/machines`).
    public struct Machine: Identifiable, Equatable {
        public var id: String { name }
        public var name: String
        public var label: String
    }

    @Published public private(set) var machines: [Machine] = []
    @Published public private(set) var machinesFor = ""

    /// Loads the machine types of a repository (once per repository).
    public func loadMachines(repository: String) async {
        guard let slug = GitHubCodespace.slug(repository), slug != machinesFor else { return }
        let result = await request("GET", "/repos/\(slug)/codespaces/machines", label: "machines")
        guard result.status == 200, let items = json(result.data)?["machines"] as? [[String: Any]] else { return }
        machinesFor = slug
        machines = items.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let cpus = (item["cpus"] as? Int).map { "\($0) lõi" } ?? ""
            let memory = (item["memory_in_bytes"] as? Double ?? (item["memory_in_bytes"] as? Int).map(Double.init))
                .map { String(format: "%.0f GB RAM", $0 / 1_073_741_824) } ?? ""
            let label = [(item["display_name"] as? String) ?? name, cpus, memory].filter { !$0.isEmpty }.joined(separator: " · ")
            return Machine(name: name, label: label)
        }
    }

    /// Creates a codespace; with `machine` empty GitHub picks the default. Returns it once GitHub accepted it.
    @discardableResult
    public func create(repository: String, branch: String, machine: String = "", displayName: String = "") async -> GitHubCodespace? {
        guard let slug = GitHubCodespace.slug(repository) else {
            message = "Chọn một repo trong danh sách, hoặc nhập dạng chủ/tên hay link GitHub."
            return nil
        }
        guard creating.isEmpty else {
            message = "Đang tạo một codespace khác: đợi xong rồi tạo tiếp."
            return nil
        }
        creating = "Đang tạo codespace cho \(slug)…"
        defer { creating = "" }
        var body: [String: Any] = ["idle_timeout_minutes": 30]
        let ref = branch.trimmingCharacters(in: .whitespaces)
        if !ref.isEmpty { body["ref"] = ref }
        if !machine.isEmpty { body["machine"] = machine }
        // Several codespaces of one repository are told apart by their names.
        let label = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { body["display_name"] = String(label.prefix(48)) }
        let result = await request("POST", "/repos/\(slug)/codespaces", body: body, label: "create")
        guard result.status == 201 || result.status == 202, let created = json(result.data).flatMap(GitHubCodespace.parse) else {
            message = explain(result.status, result.data)
            return nil
        }
        store(created)
        log("create: accepted (\(created.state))")
        message = "Đã tạo “\(created.displayName)”. GitHub đang dựng máy (thường 1–3 phút); tự tắt sau 30 phút không dùng."
        return created
    }

    /// Creates the codespace, then opens its terminal as soon as it is up (the row shows each step).
    public func createAndOpenTerminal(repository: String, branch: String, machine: String, displayName: String = "") async -> Bool {
        guard let codespace = await create(repository: repository, branch: branch, machine: machine, displayName: displayName) else { return false }
        return await openTerminal(codespace)
    }

    /// Starts a stopped codespace and waits until GitHub reports it running.
    @discardableResult
    public func start(_ codespace: GitHubCodespace) async -> Bool {
        let name = codespace.name
        guard activity[name] == nil else { return false }
        rowError[name] = nil
        activity[name] = "Đang bật…"
        defer { activity[name] = nil }
        return await startAndWait(codespace)
    }

    /// Up to six minutes; a start GitHub did not take (still shutting down, for instance) is sent once more.
    private func startAndWait(_ codespace: GitHubCodespace) async -> Bool {
        let name = codespace.name
        let started = Date()
        var lastStart = Date.distantPast
        var starts = 0
        func sendStart() async -> Bool {
            lastStart = Date()
            starts += 1
            let result = await request("POST", "/user/codespaces/\(name)/start", label: "start")
            switch result.status {
            case 200...299, 304:
                if let item = json(result.data).flatMap(GitHubCodespace.parse) { store(item) }
                return true
            case 409:
                return true
            default:
                rowError[name] = explain(result.status, result.data)
                return false
            }
        }
        if !codespace.isRunning, codespace.canStart {
            guard await sendStart() else { return false }
        }
        var failures = 0
        for _ in 0..<72 {
            let result = await request("GET", "/user/codespaces/\(name)", label: "state")
            if result.status == 200, let current = json(result.data).flatMap(GitHubCodespace.parse) {
                failures = 0
                store(current)
                if current.isRunning {
                    log("start: running after \(Int(Date().timeIntervalSince(started))) s")
                    return true
                }
                if ["Failed", "Deleted", "Unavailable"].contains(current.state) {
                    rowError[name] = "GitHub báo codespace: \(current.stateLabel). Mở bản Web để xem chi tiết."
                    log("start: ended in state \(current.state)", level: "warning")
                    return false
                }
                if current.canStart, starts < 3, Date().timeIntervalSince(lastStart) > 15 {
                    guard await sendStart() else { return false }
                }
                activity[name] = "\(current.stateLabel)… \(Self.clock(Date().timeIntervalSince(started)))"
            } else {
                failures += 1
                if failures >= 3 {
                    rowError[name] = explain(result.status, result.data)
                    return false
                }
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return false }
        }
        rowError[name] = "Codespace chưa sẵn sàng sau 6 phút. Bấm Tải lại hoặc mở bản Web để xem."
        log("start: not running after 6 minutes", level: "warning")
        return false
    }

    public func stop(_ codespace: GitHubCodespace) async {
        let name = codespace.name
        guard activity[name] == nil else { return }
        rowError[name] = nil
        activity[name] = "Đang dừng…"
        defer { activity[name] = nil }
        let tabs = Set(AlpineTerminalManager.shared.tabs(ofCodespace: name).map(\.id))
        let result = await request("POST", "/user/codespaces/\(name)/stop", label: "stop")
        guard (200...299).contains(result.status) || result.status == 304 else {
            rowError[name] = explain(result.status, result.data)
            return
        }
        if let item = json(result.data).flatMap(GitHubCodespace.parse) { store(item) }
        // Its terminals and project are let go at once (the shells end with it anyway).
        wentAway(name, deleted: false, closing: tabs)
        // Usually under half a minute; after one minute the list's own follow-up takes over.
        let started = Date()
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            let state = await request("GET", "/user/codespaces/\(name)", label: "state")
            guard state.status == 200, let current = json(state.data).flatMap(GitHubCodespace.parse) else { continue }
            store(current)
            if !current.isSettling { return }
            activity[name] = "\(current.stateLabel)… \(Self.clock(Date().timeIntervalSince(started)))"
        }
    }

    public func delete(_ codespace: GitHubCodespace) async {
        let name = codespace.name
        guard activity[name] == nil else { return }
        rowError[name] = nil
        activity[name] = "Đang xoá…"
        defer { activity[name] = nil }
        let tabs = Set(AlpineTerminalManager.shared.tabs(ofCodespace: name).map(\.id))
        let result = await request("DELETE", "/user/codespaces/\(name)", label: "delete")
        if (200...299).contains(result.status) || result.status == 404 {
            codespaces.removeAll { $0.name == name }
            wentAway(name, deleted: true, closing: tabs)
            message = "Đã xoá codespace “\(codespace.displayName)”."
        } else {
            rowError[name] = explain(result.status, result.data)
        }
    }

    /// The one-tap path: start it (when stopped) and wait until it runs, start the VM if it is off, make sure `gh`
    /// is installed, then open a terminal tab with `gh codespace ssh`. Every step shows on the codespace's row.
    @discardableResult
    public func openTerminal(_ codespace: GitHubCodespace) async -> Bool {
        let name = codespace.name
        guard activity[name] == nil else { return false }
        rowError[name] = nil
        activity[name] = codespace.isRunning ? "Đang chuẩn bị terminal…" : "Đang bật…"
        defer { activity[name] = nil }
        let started = Date()
        if !codespace.isRunning {
            guard await startAndWait(codespace) else { return false }
        }
        guard let command = await terminalCommand(codespace) else { return false }
        // The tab is that codespace's terminal (cloud icon, its name) until its shell ends.
        NotificationCenter.default.post(name: .cityiscodingRunInTerminal, object: nil,
                                        userInfo: ["command": command, "title": codespace.displayName, "codespace": name])
        let folder = codespace.repository.split(separator: "/").last.map(String.init) ?? ""
        message = "Đã mở terminal của “\(codespace.displayName)”" + (folder.isEmpty ? "." : " (dự án ở /workspaces/\(folder)).")
        log("terminal: opened after \(Int(Date().timeIntervalSince(started))) s")
        return true
    }

    /// Prepares the VM (see `prepareGuest`) and returns the line a terminal tab runs to open a shell in the codespace.
    public func terminalCommand(_ codespace: GitHubCodespace) async -> String? {
        let name = codespace.name
        guard GitHubCodespace.isSafeName(name) else { return nil }
        if let failure = await prepareGuest(report: { [weak self] step in self?.activity[name] = step }) {
            rowError[name] = failure
            return nil
        }
        return CodespaceScripts.shellCommand(name)
    }

    private var guestPrepared = false
    private var preparedToken = 0

    /// Starts the VM when it is off and makes sure it has `gh`, `ssh`, the `cityiscoding-cs` helper and the current
    /// token (in a private file: never on the screen or in the history). nil when ready, else what went wrong.
    public func prepareGuest(report: @escaping (String) -> Void) async -> String? {
        if !VMGuestSSH.shared.isConnected {
            report("Đang khởi động máy ảo…")
            let ready = await AlpineRuntimeService.shared.prepare { stage in report("Máy ảo: " + stage) }
            guard ready, VMGuestSSH.shared.isConnected else {
                log("guest: the VM did not start", level: "warning")
                return "Máy ảo chưa chạy được: mở tab Terminal xem lỗi rồi thử lại."
            }
            guestPrepared = false
        }
        let token = GitHubAccountService.shared.activeToken
        guard !token.isEmpty else { return explain(0, Data()) }
        if guestPrepared, preparedToken == token.hashValue { return nil }
        report("Đang chuẩn bị gh trong máy ảo (lần đầu có thể mất vài phút)…")
        let secret = Data(token.utf8).base64EncodedString()
        // /root is the shared folder, where ssh refuses private keys: gh gets a home on the VM disk.
        let result = await VMGuestSSH.shared.run("""
        command -v gh >/dev/null 2>&1 || apk --wait 300 add --no-cache github-cli openssh-client >/dev/null 2>&1 \\
          || apt-get install -y gh openssh-client >/dev/null 2>&1
        command -v ssh >/dev/null 2>&1 || apk --wait 300 add --no-cache openssh-client >/dev/null 2>&1 \\
          || apt-get install -y openssh-client >/dev/null 2>&1
        command -v gh >/dev/null 2>&1 || { echo NOGH; exit 1; }
        D=/var/lib/cityiscoding-git; umask 077; mkdir -p "$D" /var/lib/cityiscoding-home; printf %s '\(secret)' | base64 -d > "$D/gh-token"
        \(CodespaceScripts.installHelper)
        echo READY
        """, timeout: 360)
        guard result.output.contains("READY") else {
            log("guest: gh install failed", level: "warning")
            return "Không cài được gh trong máy ảo (kiểm tra mạng của máy ảo)."
        }
        guestPrepared = true
        preparedToken = token.hashValue
        return nil
    }

    /// Runs `remoteCommand` (see `CodespaceScripts.remote`) in codespace `name` through the VM, reading `stdin` (a VM
    /// path) and piping its output to `pipeTo` (a VM command) when given. The helper is installed again when it is
    /// missing (another VM, a reset disk).
    public func exec(_ name: String, _ remoteCommand: String, stdin: String? = nil, pipeTo: String? = nil,
                     timeout: TimeInterval = 120, maxBytes: Int = 8 * 1024 * 1024,
                     report: @escaping (String) -> Void = { _ in }) async -> (code: Int32, output: String) {
        guard GitHubCodespace.isSafeName(name) else { return (2, "invalid codespace name") }
        var line = CodespaceScripts.vm(name, remoteCommand)
        line += stdin.map { " < " + CodespaceScripts.quote($0) } ?? " </dev/null"
        if let pipeTo { line += " | " + pipeTo }
        for attempt in 0..<2 {
            if attempt == 1 { guestPrepared = false }
            if let failure = await prepareGuest(report: report) { return (-1, failure) }
            let result = await VMGuestSSH.shared.run(line, timeout: timeout, maxBytes: maxBytes)
            if result.code == 127, result.output.contains("cityiscoding-cs"), attempt == 0 { continue }
            return result
        }
        return (-1, "")
    }

    /// A real `git clone` into a folder of the user's choosing under the projects folder.
    public func clone(repository: String, folder: String, parent: URL, branch: String = "",
                      progress: ((String, String, Double?) -> Void)? = nil) async -> URL? {
        guard let slug = GitHubCodespace.slug(repository) else {
            cloneMessage = "Nhập repo dạng chủ/tên hoặc link GitHub."
            return nil
        }
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = name.isEmpty ? String(slug.split(separator: "/")[1]) : name
        guard GitHubCodespace.isSafeName(target), target != ".", target != ".." else {
            cloneMessage = "Tên thư mục chỉ gồm chữ, số, - _ ."
            return nil
        }
        guard VMGuestSSH.shared.isConnected else {
            cloneMessage = "Mở tab Terminal và đợi máy ảo chạy trước."
            return nil
        }
        let destination = parent.appendingPathComponent(target, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            cloneMessage = "Đã có thư mục “\(target)”. Đặt tên khác."
            return nil
        }
        guard cloning.isEmpty else {
            cloneMessage = "Đang có một bản clone khác trong máy ảo."
            return nil
        }
        cloning = "Đang git clone \(slug)…"
        defer { cloning = "" }
        var cloned: URL?
        do {
            let guest = SSHWorkspaceService.shellQuote(AlpineRuntimeService.shared.guestPath(for: destination))
            let secret = Data(GitHubAccountService.shared.activeToken.utf8).base64EncodedString()
            let ref = branch.trimmingCharacters(in: .whitespaces)
            let branchArgument = ref.isEmpty ? "" : "--branch " + SSHWorkspaceService.shellQuote(ref)
            // The clone happens on the VM's own disk and is copied to the shared folder afterwards: git reading back
            // the pack it had just written on the 9p share failed with "pack … is corrupt".
            // Fast first, complete afterwards: only the newest commit is downloaded (`--depth 1`, was 50), the project
            // opens, and the rest of the history follows in the background on the VM disk; its packs are copied in
            // (checked byte for byte) before the clone stops being shallow.
            // The copy is checked by git itself (packs compared, files hashed once against the commit): comparing
            // every file of both copies read the whole project twice, once through the slow share.
            let script = """
            command -v git >/dev/null 2>&1 || apk --wait 300 add --no-cache git >/dev/null 2>&1
            DEST=\(guest)
            [ -e "$DEST" ] && { echo "Thư mục đích đã tồn tại trong máy ảo"; exit 17; }
            find /var/tmp -maxdepth 1 -name 'cityiscoding-clone.*' -mtime +1 -exec rm -rf {} + 2>/dev/null
            W=$(mktemp -d /var/tmp/cityiscoding-clone.XXXXXX) || exit 1
            umask 077
            printf %s '\(secret)' | base64 -d > "$W/token"
            printf '#!/bin/sh\\ncase "$1" in Username*) echo x-access-token ;; *) cat "%s/token" ;; esac\\n' "$W" > "$W/askpass"
            chmod 700 "$W/askpass"; umask 022
            export GIT_TERMINAL_PROMPT=0
            [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
            trap 'rm -rf "$W"' EXIT
            git -c credential.helper= -c checkout.workers=0 clone --progress --depth 1 \(branchArgument) https://github.com/\(slug).git "$W/repo" 2>&1 || exit $?
            # Every branch is fetched by the next `git fetch`, not only the cloned one.
            git -C "$W/repo" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
            G="git -c safe.directory=* -c core.fileMode=false"
            copy() {
              echo "Cityiscoding: copy"
              mkdir -p "$DEST" || return 1
              ( cd "$W/repo" && tar -cf - . ) | ( cd "$DEST" && tar -xf - -o ) 2>&1 | tail -n 3
              sync; ( echo 3 > /proc/sys/vm/drop_caches ) 2>/dev/null
              echo "Cityiscoding: verify"
              for f in "$W"/repo/.git/objects/pack/*; do
                [ -e "$f" ] || continue
                cmp -s "$f" "$DEST/.git/objects/pack/${f##*/}" || return 1
              done
              $G -C "$DEST" update-index -q --refresh >/dev/null 2>&1
              $G -C "$DEST" diff-files --quiet
            }
            copy || { rm -rf "$DEST"; copy; } || { rm -rf "$DEST"; echo "Chép sang thư mục dự án bị sai dữ liệu hai lần"; exit 9; }
            # The rest of the history, in the background (the working folder and the token now belong to that job).
            cat > "$W/deepen.sh" <<'A3012_DEEPEN'
            W=$1; DEST=$2
            export GIT_TERMINAL_PROMPT=0
            [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
            P="$DEST/.git/objects/pack"
            if nice -n 10 git -C "$W/repo" -c credential.helper= -c fetch.unpackLimit=1 fetch -q --unshallow --no-tags origin; then
              ok=1
              for f in "$W"/repo/.git/objects/pack/*; do
                n=${f##*/}
                [ -e "$P/$n" ] && continue
                cp "$f" "$P/$n.part" && cmp -s "$f" "$P/$n.part" && mv "$P/$n.part" "$P/$n" || { ok=; rm -f "$P/$n.part"; }
              done
              if [ -n "$ok" ] && [ -f "$DEST/.git/shallow" ]; then
                mv "$DEST/.git/shallow" "$DEST/.git/shallow.3012"
                if git -C "$DEST" -c safe.directory='*' rev-list HEAD >/dev/null 2>&1; then rm -f "$DEST/.git/shallow.3012"
                else mv "$DEST/.git/shallow.3012" "$DEST/.git/shallow"; fi
              fi
            fi
            rm -rf "$W"
            A3012_DEEPEN
            trap - EXIT
            S=""; command -v setsid >/dev/null 2>&1 && S=setsid
            nohup $S sh "$W/deepen.sh" "$W" "$DEST" </dev/null >/dev/null 2>&1 &
            exit 0
            """
            var tail = ""
            let result = await AlpineRuntimeService.shared.exec(script, cwd: "/", timeout: 1800, maxBytes: 4096) { bytes in
                tail = String((tail + String(decoding: bytes, as: UTF8.self)).suffix(4000))
                if let step = GitParsing.cloneProgress(tail) { progress?(step.stage, step.detail, step.fraction) }
            }
            if result.exitCode == 0 {
                cloned = destination
                cloneMessage = "Đã clone vào “\(target)” (git thật: commit / push trong tab Git). Lịch sử commit cũ đang được tải thêm ở nền."
            } else {
                // Progress lines are noise in an error message.
                let output = GitParsing.scrubbed(tail).components(separatedBy: .newlines)
                    .filter { !$0.isEmpty && !$0.contains("% (") && !$0.hasPrefix("Cityiscoding:") }
                    .suffix(4).joined(separator: "\n")
                cloneMessage = result.timedOut ? "Clone quá 30 phút chưa xong." :
                    "Clone lỗi. " + (GitParsing.explain(output) ?? String(output.suffix(300)))
            }
        }
        return cloned
    }
}
