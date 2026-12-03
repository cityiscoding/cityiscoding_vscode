import Foundation
import UIKit

/// Cursor's models through the **official Cursor CLI** (`cursor-agent`, cursor.com/cli) in the terminal VM, signed
/// in with the user's own Cursor account by the CLI itself (it prints a cursor.com sign-in page and polls Cursor's
/// server; Cityiscoding only opens that page). The model list comes from `cursor-agent models` (Cursor's server for
/// that account). Cursor publishes only glibc Linux builds, so on Alpine it runs in the Debian chroot
/// (`GlibcChroot`). The app never reads the CLI's credentials and does not imitate the Cursor editor.
@MainActor
public final class CursorCLIService: ObservableObject {
    public static let shared = CursorCLIService()

    public enum Status: Equatable {
        case unknown, checking, vmNotReady, notInstalled
        case installed(version: String)
        case failed(String)
    }

    @Published public private(set) var status: Status = .unknown
    @Published public private(set) var log = ""
    @Published public private(set) var busy = false
    @Published public private(set) var models: [String] = []
    @Published public private(set) var modelNames: [String: String] = [:]
    @Published public private(set) var loginURL: URL?
    @Published public private(set) var loginMessage = ""
    @Published public private(set) var loggingIn = false
    @Published public private(set) var signedIn: Bool = UserDefaults.standard.bool(forKey: CursorCLIService.accountKey("3012.cursor.signedIn")) {
        didSet { UserDefaults.standard.set(signedIn, forKey: Self.accountKey("3012.cursor.signedIn")) }
    }
    /// What is remembered about a sign-in belongs to the account that made it.
    nonisolated static func accountKey(_ base: String) -> String { base + AgentAccountStorage.activeID(.cursor) }
    /// Identity the CLI already stored (email / login name). Tokens are not read.
    @Published public private(set) var accountEmail: String = UserDefaults.standard.string(forKey: CursorCLIService.accountKey("3012.cursor.accountEmail")) ?? "" {
        didSet { UserDefaults.standard.set(accountEmail, forKey: Self.accountKey("3012.cursor.accountEmail")) }
    }
    /// Install the newest CLI release automatically (checked at most once a day while the VM runs).
    @Published public var autoUpdate: Bool = UserDefaults.standard.object(forKey: "3012.cursor.autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "3012.cursor.autoUpdate") }
    }

    private var loginTask: Task<Void, Never>?
    private var loginWake = false
    private static let modelsKey = "3012.cursor.models"
    private static let namesKey = "3012.cursor.modelNames"
    private static let checkedKey = "3012.cursor.updateCheckedAt"
    static let wrapperMarker = "cityiscoding-cursor-agent v3"
    static let installDir = "/opt/cityiscoding-glibc/opt/cursor-agent"
    /// The chroot wrapper body, running the CLI's own launcher inside the rootfs.
    static var wrapperProgram: String {
        GlibcChroot.wrapperBody.replacingOccurrences(of: "PROG=\"$1\"; shift", with: "PROG=/opt/cursor-agent/current/cursor-agent")
    }

    private init() {
        models = UserDefaults.standard.stringArray(forKey: Self.modelsKey) ?? []
        modelNames = (UserDefaults.standard.dictionary(forKey: Self.namesKey) as? [String: String]) ?? [:]
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loginWake = true }
        }
    }

    nonisolated static let basePrelude = """
export PATH="/usr/local/bin:$PATH"
export HOME=/var/lib/cityiscoding-home
mkdir -p "$HOME" /var/cache/xdg /tmp
export TMPDIR=/tmp XDG_CACHE_HOME=/var/cache/xdg XDG_DATA_HOME=/var/cache/xdg XDG_STATE_HOME=/var/cache/xdg
for f in .cursor .config/cursor; do [ -e "$HOME/$f" ] || [ ! -e "/root/$f" ] || { mkdir -p "$(dirname "$HOME/$f")"; cp -a "/root/$f" "$HOME/$f" 2>/dev/null; }; done
D="$HOME/.3012-cursor"; mkdir -p "$D"; chmod 700 "$D"
""" + "\n"
    nonisolated static var prelude: String { basePrelude + (basePrelude.hasSuffix("\n") ? "" : "\n") + AgentAccountStorage.exports(.cursor) }


    public var isInstalled: Bool { if case .installed = status { return true } else { return false } }

    public var suggestedModels: [String] { ["auto"] + models.filter { $0 != "auto" } }

    public func displayName(for id: String) -> String {
        if let name = modelNames[id], !name.isEmpty { return name }
        return id == "auto" ? "Auto (Cursor tự chọn)" : id
    }

    private func vmReady() async -> Bool {
        guard await AlpineRuntimeService.shared.prepare(), VMGuestSSH.shared.isConnected else {
            status = .vmNotReady
            return false
        }
        return true
    }

    // MARK: - Status / install / update

    public func refreshStatus() async {
        guard await vmReady() else { return }
        status = .checking
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        if [ -x \(Self.installDir)/current/cursor-agent ] && ! grep -q '\(Self.wrapperMarker)' /usr/local/bin/cursor-agent 2>/dev/null; then
          cat > /usr/local/bin/cursor-agent <<'EOF'
        #!/bin/sh
        # \(Self.wrapperMarker): the official Cursor CLI (glibc build) in the Debian chroot of Cityiscoding.
        \(Self.wrapperProgram)
        EOF
          chmod 755 /usr/local/bin/cursor-agent
          printf '%s\\n' '#!/bin/sh' 'exec /usr/local/bin/cursor-agent "$@"' > /usr/local/bin/cursor; chmod 755 /usr/local/bin/cursor
        fi
        if [ -x \(Self.installDir)/current/cursor-agent ] && grep -q '\(Self.wrapperMarker)' /usr/local/bin/cursor-agent 2>/dev/null; then
          printf 'version:%s\\n' "$(cat \(Self.installDir)/VERSION 2>/dev/null)"
        else
          echo missing
        fi
        """, timeout: 60)
        if result.code != 0, result.output.hasPrefix("[SSH]") || result.output.isEmpty {
            status = .failed("Không đọc được trạng thái Cursor CLI (mất kết nối máy ảo).")
            return
        }
        guard let line = result.output.components(separatedBy: "\n").first(where: { $0.hasPrefix("version:") }) else {
            status = .notInstalled
            return
        }
        status = .installed(version: String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces))
        if signedIn {
            if models.isEmpty { await fetchModels() }
            if accountEmail.isEmpty { await refreshAccountIdentity() }
        }
    }

    /// The release the official installer (cursor.com/install) currently points at: (version, download prefix).
    nonisolated static func latestRelease() async -> (version: String, url: String)? {
        guard let url = URL(string: "https://cursor.com/install") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parseInstaller(String(decoding: data, as: UTF8.self))
    }

    /// `DOWNLOAD_URL="https://downloads.cursor.com/lab/<version>/${OS}/${ARCH}/agent-cli-package.tar.gz"`.
    nonisolated static func parseInstaller(_ text: String) -> (version: String, url: String)? {
        guard let regex = try? NSRegularExpression(pattern: #"https://downloads\.cursor\.com/lab/([0-9A-Za-z.\-]+)/\$\{OS\}/\$\{ARCH\}/agent-cli-package\.tar\.gz"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let version = ns.substring(with: match.range(at: 1))
        return (version, "https://downloads.cursor.com/lab/\(version)")
    }

    /// Installs (or updates to) the release cursor.com/install points at, in the Debian chroot.
    public func install() async {
        guard !busy, await vmReady() else { return }
        busy = true
        defer { busy = false }
        log = "Đang tìm bản Cursor CLI mới nhất (cursor.com/install)…\n"
        guard let release = await Self.latestRelease() else {
            log += "Không đọc được bản mới nhất từ cursor.com/install.\n"
            return
        }
        log += "Bản \(release.version). Đang tải và cài vào máy ảo (gói ~150 MB, máy ảo giả lập nên có thể mất vài phút)…\n"
        let script = Self.prelude + """
        V='\(release.version)'; BASE='\(release.url)'
        n=0
        until apk --wait 600 add --no-cache curl tar util-linux-misc ca-certificates >/tmp/3012-apk.log 2>&1; do
          n=$((n+1)); [ $n -ge 3 ] && { tail -n 4 /tmp/3012-apk.log; break; }; sleep 10
        done
        case "$(uname -m)" in aarch64|arm64) ARCH=arm64 ;; x86_64|amd64) ARCH=x64 ;; *) echo "Kiến trúc không hỗ trợ"; exit 4 ;; esac
        \(GlibcChroot.ensureScript)
        I=\(Self.installDir)
        mkdir -p "$I/versions"
        rm -rf "$I/versions/.part"; mkdir -p "$I/versions/.part"
        echo "Tải $BASE/linux/$ARCH/agent-cli-package.tar.gz…"
        curl -fSL --retry 3 -s "$BASE/linux/$ARCH/agent-cli-package.tar.gz" | tar --strip-components=1 -xzf - -C "$I/versions/.part" || { echo "Tải / giải nén Cursor CLI thất bại"; rm -rf "$I/versions/.part"; exit 5; }
        [ -x "$I/versions/.part/cursor-agent" ] || { echo "Gói Cursor CLI thiếu cursor-agent"; exit 5; }
        rm -rf "$I/versions/$V"; mv "$I/versions/.part" "$I/versions/$V"
        ln -sfn "versions/$V" "$I/current"
        echo "$V" > "$I/VERSION"
        for old in "$I"/versions/*; do [ "$old" = "$I/versions/$V" ] || rm -rf "$old"; done
        cat > /usr/local/bin/cursor-agent <<'EOF'
        #!/bin/sh
        # \(Self.wrapperMarker): the official Cursor CLI (glibc build) in the Debian chroot of Cityiscoding.
        \(Self.wrapperProgram)
        EOF
        chmod 755 /usr/local/bin/cursor-agent
        printf '%s\n' '#!/bin/sh' 'exec /usr/local/bin/cursor-agent "$@"' > /usr/local/bin/cursor
        chmod 755 /usr/local/bin/cursor
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 300"
        $T /usr/local/bin/cursor-agent --version 2>&1 | tail -n 2
        echo "__CURSOR_INSTALLED__ $V"
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 45 * 60)
        log += String(result.output.suffix(1500)) + "\n"
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
        await refreshStatus()
        // Keep the extension host's reported Cursor version in sync with the CLI edition we just installed.
        _ = await ExtensionEnvironmentUpdater.shared.refresh()
    }

    /// Daily: installs a newer official release when auto-update is on (the CLI's own updater is not used: it
    /// writes to ~/.local, outside the chroot).
    public func updateIfStale() async {
        guard autoUpdate, case .installed(let current) = status else { return }
        let last = UserDefaults.standard.double(forKey: Self.checkedKey)
        if last > 0, Date().timeIntervalSince1970 - last < 24 * 3600 { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.checkedKey)
        guard let release = await Self.latestRelease(), release.version != current else { return }
        await install()
    }

    // MARK: - Sign-in (the CLI's own browser login)

    public func switchedAccount() async {
        cancelLogin()
        loginURL = nil
        loginMessage = ""
        // Read what was remembered before anything writes to this account's keys.
        let remembered = UserDefaults.standard.bool(forKey: Self.accountKey("3012.cursor.signedIn"))
        let email = UserDefaults.standard.string(forKey: Self.accountKey("3012.cursor.accountEmail")) ?? ""
        signedIn = false
        accountEmail = email
        models = []
        modelNames = [:]
        UserDefaults.standard.removeObject(forKey: Self.modelsKey)
        UserDefaults.standard.removeObject(forKey: Self.namesKey)
        await refreshStatus()
        guard isInstalled else { return }
        await refreshAccountIdentity()
        signedIn = remembered || !accountEmail.isEmpty
        publishAccountInfo()
        // The model list takes minutes on the emulated CPU: switching does not wait for it.
        if signedIn { Task { await fetchModels() } }
    }

    private func publishAccountInfo() {
        let state = signedIn ? "đã đăng nhập" : "chưa đăng nhập"
        AgentAccountService.shared.note(.cursor, info: accountEmail.isEmpty ? state : accountEmail + " · " + state)
    }

    public func beginLogin() async {
        guard !loggingIn, await vmReady() else { return }
        if !isInstalled { await refreshStatus() }
        if !isInstalled { await install() }
        guard isInstalled else { loginMessage = "Chưa cài được Cursor CLI."; return }
        loggingIn = true
        loginURL = nil
        loginMessage = "Đang khởi động cursor-agent login…"
        let script = Self.prelude + """
        : > "$D/login.out"; : > "$D/login.done"
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh -c 'NO_OPEN_BROWSER=1 script -qfc "cursor-agent login" /dev/null >> "$HOME/.3012-cursor/login.out" 2>&1 </dev/null; echo "exit:$?" > "$HOME/.3012-cursor/login.done"' </dev/null >/dev/null 2>&1 &
        echo started
        """
        let started = await VMGuestSSH.shared.run(script, timeout: 30)
        guard started.output.contains("started") else {
            loginMessage = "Không khởi động được cursor-agent login: " + String(started.output.prefix(200))
            loggingIn = false
            return
        }
        loginTask?.cancel()
        loginTask = Task { await self.pollLogin() }
    }

    private func pollLogin() async {
        let startedAt = Date()
        var failures = 0
        while !Task.isCancelled, Date().timeIntervalSince(startedAt) < 15 * 60 {
            let result = await VMGuestSSH.shared.run(Self.prelude + "tail -c 6000 \"$D/login.out\"; printf '\\n__DONE__:%s' \"$(cat \"$D/login.done\" 2>/dev/null)\"", timeout: 30)
            let text = ClaudeCodeSSHService.stripANSI(result.output)
            if !text.contains("__DONE__:") {
                failures += 1
                if failures >= 20 { loginMessage = "Mất kết nối tới máy ảo khi chờ đăng nhập."; loggingIn = false; return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            failures = 0
            if loginURL == nil, let url = Self.findLoginURL(in: text) {
                loginURL = url
                UIPasteboard.general.string = url.absoluteString
                loginMessage = "Đăng nhập Cursor trong Safari (liên kết đã được sao chép). Cityiscoding chờ CLI xác nhận…"
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            } else if loginURL == nil {
                let last = text.components(separatedBy: "__DONE__:").first?.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
                loginMessage = (last.isEmpty ? "Đang chờ cursor-agent…" : String(last.prefix(160))) + " (\(Int(Date().timeIntervalSince(startedAt))) s)"
            }
            let done = text.components(separatedBy: "__DONE__:").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !done.isEmpty {
                let ok = done == "exit:0"
                signedIn = ok || signedIn
                loggingIn = false
                if ok {
                    loginMessage = "Đã đăng nhập Cursor. Đang lấy danh sách model…"
                    await fetchModels()
                    await refreshAccountIdentity()
                    let who = accountEmail.isEmpty ? "" : " · " + accountEmail
                    loginMessage = "Đã đăng nhập Cursor" + who + ". " + (models.isEmpty ? "" : "\(models.count) model từ Cursor.")
                } else {
                    loginMessage = "cursor-agent login kết thúc: " + String(text.components(separatedBy: "__DONE__:").first?.suffix(300) ?? "")
                }
                return
            }
            loginWake = false
            for _ in 0..<5 {
                if loginWake || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        loggingIn = false
    }

    public func cancelLogin() {
        loginTask?.cancel()
        loggingIn = false
        Task { _ = await VMGuestSSH.shared.run("pkill -f 'cursor-agent login' 2>/dev/null; true", timeout: 20) }
    }

    public func logout() async {
        guard await vmReady() else { return }
        _ = await VMGuestSSH.shared.run(Self.prelude + "cursor-agent logout 2>&1 | tail -n 2", timeout: 120)
        signedIn = false
        accountEmail = ""
        loginMessage = "Đã đăng xuất Cursor."
    }

    /// Reads email / login name from Cursor CLI config files. Does not copy tokens or cookies.
    public func refreshAccountIdentity() async {
        guard await vmReady() else { return }
        let script = Self.prelude + """
        grep -RhoE '"email"[[:space:]]*:[[:space:]]*"[^"]+"|"userEmail"[[:space:]]*:[[:space:]]*"[^"]+"|"user_email"[[:space:]]*:[[:space:]]*"[^"]+"|"accountEmail"[[:space:]]*:[[:space:]]*"[^"]+"' \
          "$HOME/.cursor" "$HOME/.config/cursor" "$HOME/.3012-cursor" 2>/dev/null | head -n 8
        grep -RhoE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}' "$HOME/.3012-cursor/login.out" 2>/dev/null | head -n 4
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 30)
        let emails = result.output
            .components(separatedBy: .newlines)
            .compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("[SSH]") || trimmed.isEmpty { return nil }
                if let at = trimmed.range(of: #"([A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,})"#, options: .regularExpression) {
                    return String(trimmed[at])
                }
                return nil
            }
        if let email = emails.first {
            accountEmail = email
            publishAccountInfo()
        }
    }

    nonisolated static func findLoginURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://(?:www\.)?cursor\.com/loginDeepControl\S+"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return URL(string: ns.substring(with: match.range))
    }

    // MARK: - Models (`cursor-agent models` = Cursor's list for this account)

    @discardableResult
    public func fetchModels() async -> Bool {
        guard await vmReady() else { return false }
        let result = await VMGuestSSH.shared.run(Self.prelude + "NO_COLOR=1 cursor-agent models 2>&1", timeout: 300)
        let text = ClaudeCodeSSHService.stripANSI(result.output)
        let parsed = Self.parseModels(text)
        guard !parsed.isEmpty else {
            if text.contains("Authentication required") { signedIn = false }
            log += "cursor-agent models: " + String(text.suffix(400)) + "\n"
            return false
        }
        signedIn = true
        models = parsed.map { $0.id }
        modelNames = Dictionary(parsed.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        UserDefaults.standard.set(models, forKey: Self.modelsKey)
        UserDefaults.standard.set(modelNames, forKey: Self.namesKey)
        AIAgentService.current?.upsertCursorProfile(models: suggestedModels)
        if accountEmail.isEmpty { await refreshAccountIdentity() }
        return true
    }

    /// Lines after "Available models": `<id> - <name> (current, default)`, until the "Tip:" line.
    nonisolated static func parseModels(_ text: String) -> [(id: String, name: String)] {
        guard let start = text.range(of: "Available models") else { return [] }
        var result: [(String, String)] = []
        for raw in text[start.upperBound...].components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("Tip:") { break }
            var id = line
            var name = ""
            if let dash = line.range(of: " - ") {
                id = String(line[..<dash.lowerBound])
                name = String(line[dash.upperBound...])
            }
            id = id.components(separatedBy: " (").first?.trimmingCharacters(in: .whitespaces) ?? id
            if let paren = name.range(of: " (", options: .backwards) { name = String(name[..<paren.lowerBound]) }
            guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:\-\[\]=,]*$"#, options: .regularExpression) != nil else { continue }
            result.append((id, name))
        }
        return result
    }

    // MARK: - Agent

    /// Set by the agent panel: the open project as the VM sees it, plus save/reload of the editor around a run.
    public struct WorkspaceBridge {
        public var guestDirectory: () -> String?
        public var hostRoot: () -> URL?
        public var saveEditors: () -> Void
        public var reloadFromDisk: () -> Void
        public init(guestDirectory: @escaping () -> String?, hostRoot: @escaping () -> URL?,
                    saveEditors: @escaping () -> Void, reloadFromDisk: @escaping () -> Void) {
            self.guestDirectory = guestDirectory
            self.hostRoot = hostRoot
            self.saveEditors = saveEditors
            self.reloadFromDisk = reloadFromDisk
        }
    }
    public static var workspaceBridge: WorkspaceBridge?
    /// Set by the agent for the reply being written: (project-relative path, content before the run or nil for a
    /// new file, content now) for every file Cursor changed — shown as diff cards.
    public static var editSink: ((String, String?, String) -> Void)?
    /// Each tool Cursor starts ("name detail", false) and finishes (true), for the run detail panel.
    public static var activitySink: ((String, Bool) -> Void)?
    /// (tool line id, result) of each finished tool, shown under its line.
    public static var resultSink: ((String, AgentToolResult) -> Void)?

    /// Project-relative path for a path Cursor printed (absolute guest path or relative to the project).
    nonisolated static func relativePath(_ raw: String, directory: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        if path.hasPrefix(prefix) {
            path = String(path.dropFirst(prefix.count))
        } else if path.hasPrefix("/") {
            return nil
        }
        while path.hasPrefix("./") { path.removeFirst(2) }
        return path.isEmpty || path.hasPrefix("../") ? nil : path
    }

    /// Replaces the app's tag-protocol rules (Cursor edits with its own tools here) and keeps the context sections.
    nonisolated static func agentModePrompt(system: String, directory: String, agent: String = "Cursor") -> String {
        let rules = """
        You are \(agent)'s coding agent running headless with full permission inside the user's project at \(directory) — the Linux VM of the Cityiscoding iOS editor; the files are shared live with the editor on the iPhone.
        Do the WHOLE task yourself with your own tools: read the files you need, edit/write files directly, run shell commands to build / test / run, fix whatever fails, and keep going until the task is completely done. Never stop to ask for permission, never say you are in Ask mode, and never just print code for the user to paste — apply it.
        Shell commands run in a Debian glibc chroot of the VM (no GUI, Docker or sudo prompts). Reply in the user's language and finish with a short summary of what you changed and how you verified it.
        Save tokens: start from the Project map / Code graph and Skill library sections below — open the files and lines they name instead of listing or grepping the whole tree, and follow a skill that matches the task.
        Ignore every mention below of <file_edit>, <file_patch>, <run_command>, <read_file> or other XML tool tags: they are not processed in this mode.
        """
        guard let range = system.range(of: "\n\nActive file:") else { return rules + "\n\n" + system }
        return rules + String(system[range.lowerBound...])
    }

    /// A short line for a Cursor `tool_call` event (`{"readToolCall": {"args": {...}}}` or `{"function": {...}}`).
    nonisolated static func toolSummary(_ call: [String: Any]) -> (name: String, detail: String, writes: Bool)? {
        guard let (key, raw) = call.first(where: { $0.value is [String: Any] }), let body = raw as? [String: Any] else { return nil }
        var name = key.hasSuffix("ToolCall") ? String(key.dropLast("ToolCall".count)) : key
        var args = body["args"] as? [String: Any] ?? [:]
        if key == "function" {
            name = body["name"] as? String ?? "tool"
            if let text = body["arguments"] as? String, let data = text.data(using: .utf8),
               let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { args = parsed }
        }
        let detail = ["path", "filePath", "file_path", "command", "pattern", "globPattern", "query", "url", "directory"]
            .lazy.compactMap { args[$0] as? String }.first ?? ""
        let lower = name.lowercased()
        let writes = lower.contains("write") || lower.contains("edit") || lower.contains("delete") || lower.contains("replace")
        return (name, String(detail.replacingOccurrences(of: "\n", with: " ").prefix(160)), writes)
    }

    /// Cursor's own agent loop (`cursor-agent -p --force --output-format stream-json`) run in the project folder:
    /// it reads, edits and runs commands itself; its messages and tool calls stream into the chat as they happen.
    public static func streamAgent(system: String, history: [AIChatTurn], model: String,
                                   emit: @escaping (String) -> Void) async throws {
        guard let bridge = workspaceBridge, let projectDirectory = bridge.guestDirectory(), !projectDirectory.isEmpty else {
            // No project open: the old read-only answer.
            emit(try await answerForAgent(system: system, history: history, model: model))
            return
        }
        // A project folder that no longer exists (moved by the layout migration, deleted in Files) must not end the
        // run with "can't cd": Cursor then works in /root, where every project lives.
        let projectMissing = bridge.hostRoot().map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        let directory = projectMissing ? "/root" : projectDirectory
        let service = CursorCLIService.shared
        guard await service.vmReady() else {
            throw NSError(domain: "Cursor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Máy ảo terminal chưa sẵn sàng."])
        }
        if !service.isInstalled { await service.refreshStatus() }
        guard service.isInstalled else {
            throw NSError(domain: "Cursor", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa cài Cursor CLI. Mở Cấu hình AI › Cursor để cài và đăng nhập."])
        }
        var transcript = [agentModePrompt(system: system, directory: directory)]
        for turn in history { transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text) }
        let prompt = String(transcript.joined(separator: "\n\n").suffix(180_000))
        let b64 = Data(prompt.utf8).base64EncodedString()
        var chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosen == "default" || (!service.models.isEmpty && !service.suggestedModels.contains(chosen)) { chosen = "auto" }
        let modelArg = chosen.isEmpty ? "" : " --model " + SSHWorkspaceService.shellQuote(chosen)
        let id = "a" + String(UUID().uuidString.prefix(8)).lowercased()
        let probe = AIStreamProbe.current
        let script = prelude + """
        exec </dev/null
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd \(SSHWorkspaceService.shellQuote(directory)) 2>/dev/null || cd /root
        NO_COLOR=1 cursor-agent -p --output-format stream-json --force --trust\(modelArg) "$(cat "$D/\(id).prompt")"
        RC=$?; rm -f "$D/\(id).prompt"; exit $RC
        """
        bridge.saveEditors()
        defer { bridge.reloadFromDisk() }
        // What the project looks like before Cursor touches it: every change becomes a diff card (with Undo).
        let hostRoot = bridge.hostRoot()
        let snapshot: (files: [String: String], truncated: Bool) = await {
            guard let hostRoot else { return ([:], true) }
            return await Task.detached(priority: .userInitiated) {
                WorkspaceManager.diskTextSnapshot(root: hostRoot, limitFiles: 3000, limitBytes: 24 * 1024 * 1024)
            }.value
        }()
        var startedBefore: [String: String] = [:]
        var startedNew: Set<String> = []
        func before(_ rel: String) -> String? { snapshot.files[rel] ?? startedBefore[rel] }
        func noteStart(_ rel: String) {
            guard let hostRoot, snapshot.files[rel] == nil, startedBefore[rel] == nil, !startedNew.contains(rel) else { return }
            if let text = try? String(contentsOf: hostRoot.appendingPathComponent(rel), encoding: .utf8) {
                startedBefore[rel] = text
            } else {
                startedNew.insert(rel)
            }
        }
        func report(_ rel: String) {
            guard let hostRoot else { return }
            let url = hostRoot.appendingPathComponent(rel)
            let now = try? String(contentsOf: url, encoding: .utf8)
            let old = before(rel)
            if now == nil && FileManager.default.fileExists(atPath: url.path) { return } // binary
            guard now != old else { return }
            editSink?(rel, old, now ?? "")
        }

        final class RunState {
            var buffer: [UInt8] = []
            var plain: [String] = []
            var emittedText = false
            var resultText = ""
            var isError = false
            var changed: [String] = []
            var process: AlpineProcess?
            /// Cursor's `call_id` → the id on the tool's line.
            var toolLines: [String: String] = [:]
            var toolCount = 0
        }
        let state = RunState()
        func handle(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                state.plain.append(ClaudeCodeSSHService.stripANSI(trimmed))
                if state.plain.count > 60 { state.plain.removeFirst() }
                return
            }
            switch event["type"] as? String ?? "" {
            case "system":
                if let model = event["model"] as? String { probe?.noteModel(model) }
            case "assistant":
                let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                let text = content.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined()
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emit((state.emittedText ? "\n\n" : "") + text)
                    state.emittedText = true
                }
            case "tool_call":
                guard let call = event["tool_call"] as? [String: Any], let tool = toolSummary(call) else { return }
                let subtype = event["subtype"] as? String ?? ""
                let rel = tool.writes ? relativePath(tool.detail, directory: directory) : nil
                if subtype == "started" {
                    activitySink?("\(tool.name) \(tool.detail)", false)
                } else if subtype == "completed" {
                    activitySink?("\(tool.name) \(tool.detail)", true)
                }
                let callID = (event["call_id"] as? String) ?? "\(tool.name) \(tool.detail)"
                if subtype == "started" {
                    if let rel { noteStart(rel) }
                    state.toolCount += 1
                    let lineID = "\(id)-\(state.toolCount)"
                    state.toolLines[callID] = lineID
                    emit("\n\n" + (tool.writes ? "✏️" : "🔧") + " `\(tool.name)\(tool.detail.isEmpty ? "" : " " + tool.detail)`"
                        + AgentTimeline.toolTag(lineID))
                    state.emittedText = true
                } else if subtype == "completed", let lineID = state.toolLines[callID], let result = AgentToolResult.cursor(call) {
                    resultSink?(lineID, result)
                }
                if subtype == "completed", tool.writes, !tool.detail.isEmpty {
                    if !state.changed.contains(tool.detail) { state.changed.append(tool.detail) }
                    if let rel { report(rel) }
                    bridge.reloadFromDisk()
                }
            case "result":
                state.resultText = event["result"] as? String ?? ""
                state.isError = (event["is_error"] as? Bool) ?? ((event["subtype"] as? String) == "error")
            default:
                break
            }
        }

        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                let process = VMGuestSSH.shared.startProcess(program: "/bin/sh", arguments: ["-c", script],
                                                             environment: ["TERM": "dumb", "NO_COLOR": "1"], cwd: directory)
                state.process = process
                var resumed = false
                let liveness = VMGuestSSH.shared.watchLiveness(process)
                let watchdog = DispatchWorkItem { [weak process] in process?.signal(15) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 45 * 60, execute: watchdog)
                process.onOutput = { bytes in
                    state.buffer.append(contentsOf: bytes)
                    while let nl = state.buffer.firstIndex(of: 0x0A) {
                        let line = String(decoding: state.buffer[..<nl], as: UTF8.self)
                        state.buffer.removeSubrange(...nl)
                        handle(line)
                    }
                }
                process.onExit = { status in
                    liveness.cancel()
                    watchdog.cancel()
                    guard !resumed else { return }
                    resumed = true
                    if !state.buffer.isEmpty { handle(String(decoding: state.buffer, as: UTF8.self)); state.buffer.removeAll() }
                    cont.resume(returning: status > 255 ? status >> 8 : status)
                }
            }
        } onCancel: {
            Task { @MainActor in state.process?.signal(15) }
        }
        try Task.checkCancellation()

        if !state.emittedText, !state.resultText.isEmpty { emit(state.resultText) }
        // The disk is the truth: changes made through shell commands, or whose events were lost, still get a card.
        if let hostRoot {
            let after = await Task.detached(priority: .userInitiated) {
                WorkspaceManager.diskTextSnapshot(root: hostRoot, limitFiles: 3000, limitBytes: 24 * 1024 * 1024)
            }.value
            var touched = Set(snapshot.files.keys).union(startedBefore.keys).union(startedNew)
            if !snapshot.truncated && !after.truncated { touched.formUnion(after.files.keys) }
            // Comparing many megabytes of text stays off the main thread.
            var known: [String: String] = [:]
            for rel in touched { if let old = before(rel) { known[rel] = old } }
            let changes = await Task.detached(priority: .userInitiated) { () -> [(String, String?, String)] in
                touched.sorted().compactMap { rel in
                    let url = hostRoot.appendingPathComponent(rel)
                    let old = known[rel]
                    let now = after.files[rel] ?? (try? String(contentsOf: url, encoding: .utf8))
                    if now == nil, old == nil { return nil }
                    if now == nil, after.truncated || FileManager.default.fileExists(atPath: url.path) { return nil }
                    return now != old ? (rel, old, now ?? "") : nil
                }
            }.value
            for change in changes { editSink?(change.0, change.1, change.2) }
        }
        guard code == 0, !state.isError else {
            let text = ([state.resultText] + state.plain).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            var hint = ""
            if text.contains("Authentication required") {
                service.signedIn = false
                hint = "\n\nCursor CLI chưa đăng nhập: mở Cấu hình AI › Cursor › Đăng nhập."
            } else if text.lowercased().contains("unknown option") || text.lowercased().contains("unknown argument") {
                hint = "\n\nBản Cursor CLI trong máy ảo quá cũ: mở Cấu hình AI › Cursor để cập nhật."
            }
            if state.emittedText && text.isEmpty { return }
            throw NSError(domain: "Cursor", code: Int(code), userInfo: [NSLocalizedDescriptionKey:
                (text.isEmpty ? "Cursor CLI thoát với mã \(code)." : String(text.suffix(900))) + hint])
        }
    }

    /// One answer from `cursor-agent -p --mode ask` (read-only: edits come back as the app's reviewed blocks).
    public static func answerForAgent(system: String, history: [AIChatTurn], model: String) async throws -> String {
        let service = CursorCLIService.shared
        guard await service.vmReady() else {
            throw NSError(domain: "Cursor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Máy ảo terminal chưa sẵn sàng."])
        }
        if !service.isInstalled { await service.refreshStatus() }
        guard service.isInstalled else {
            throw NSError(domain: "Cursor", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa cài Cursor CLI. Mở Cấu hình AI › Cursor để cài và đăng nhập."])
        }
        var transcript: [String] = []
        if !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(system) }
        for turn in history { transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text) }
        let prompt = String(transcript.joined(separator: "\n\n").suffix(180_000))
        let b64 = Data(prompt.utf8).base64EncodedString()
        var chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosen == "default" || (!service.models.isEmpty && !service.suggestedModels.contains(chosen)) { chosen = "auto" }
        let modelArg = chosen.isEmpty ? "" : " --model " + SSHWorkspaceService.shellQuote(chosen)
        let id = "q" + String(UUID().uuidString.prefix(8)).lowercased()
        let script = prelude + """
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd "$HOME"
        NO_COLOR=1 cursor-agent -p --output-format text --mode ask --trust\(modelArg) "$(cat "$D/\(id).prompt")" 2>&1
        RC=$?; rm -f "$D/\(id).prompt"; exit $RC
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 30 * 60)
        let text = ClaudeCodeSSHService.stripANSI(result.output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.code == 0 else {
            var hint = ""
            if text.contains("Authentication required") {
                service.signedIn = false
                hint = "\n\nCursor CLI chưa đăng nhập: mở Cấu hình AI › Cursor › Đăng nhập."
            } else if text.lowercased().contains("model") {
                hint = "\n\nModel `\(chosen)` không dùng được với tài khoản này: đã làm mới danh sách model từ Cursor."
                Task { @MainActor in await service.fetchModels() }
            }
            throw NSError(domain: "Cursor", code: Int(result.code), userInfo: [NSLocalizedDescriptionKey: String(text.suffix(900)) + hint])
        }
        return text
    }
}
