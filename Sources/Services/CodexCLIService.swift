import Foundation
import UIKit

/// ChatGPT's models through the **official OpenAI Codex CLI** (github.com/openai/codex) in the terminal VM, signed in
/// by the CLI itself with the user's ChatGPT account: `codex login --device-auth` (a code typed on an OpenAI page,
/// like Copilot) or, when device codes are not enabled for the account, its browser sign-in whose localhost callback
/// is forwarded into the VM. Several accounts each get their own `CODEX_HOME`. The release is the static musl
/// build, so it runs on Alpine as well as on Debian / Ubuntu, and its SHA-256 is checked against the digest GitHub
/// publishes. Cityiscoding never reads the CLI's credentials (`auth.json` stays in the VM).
@MainActor
public final class CodexCLIService: ObservableObject {
    public static let shared = CodexCLIService()

    public enum Status: Equatable {
        case unknown, checking, vmNotReady, notInstalled
        case installed(version: String)
        case failed(String)
    }

    @Published public private(set) var status: Status = .unknown
    @Published public private(set) var installLog = ""
    @Published public private(set) var isInstalling = false
    @Published public private(set) var loginURL: URL?
    @Published public private(set) var loginCode = ""
    @Published public private(set) var loginMessage = ""
    @Published public private(set) var loggingIn = false
    /// What `codex login status` said for the active account (never a token).
    @Published public private(set) var signedIn: Bool = UserDefaults.standard.bool(forKey: CodexCLIService.accountKey("3012.codex.signedIn")) {
        didSet { UserDefaults.standard.set(signedIn, forKey: Self.accountKey("3012.codex.signedIn")) }
    }
    /// Bumped when a sign-in started in the app is verified (the chat then resends the waiting message).
    @Published public private(set) var loginSucceededCount = 0
    /// Model ids the user added (Codex has no listing command; "default" is the account's own choice).
    @Published public var extraModels: [String] = UserDefaults.standard.stringArray(forKey: "3012.codex.models") ?? [] {
        didSet {
            UserDefaults.standard.set(extraModels, forKey: "3012.codex.models")
            AIAgentService.current?.upsertCodexProfile(models: suggestedModels)
        }
    }

    nonisolated static func accountKey(_ base: String) -> String { base + AgentAccountStorage.activeID(.codex) }

    private var loginTask: Task<Void, Never>?
    private var loginWake = false
    private var switchedToBrowser = false
    private var loginMethod: LoginMethod = .deviceCode

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loginWake = true }
        }
    }

    /// The sign-in job, detached from SSH: device code, then the browser flow when OpenAI refuses device codes
    /// (HTTP 404 "not enabled", or another 4xx on the user-code request). `$1` = device | browser.
    nonisolated static let loginScript = #"""
    #!/bin/sh
    D="$HOME/.3012-codex"
    OUT="$D/login.out"
    rc=1
    if [ "$1" != browser ]; then
      codex login --device-auth >> "$OUT" 2>&1 </dev/null; rc=$?
      if [ "$rc" != 0 ] && grep -qiE 'not enabled|device code request failed|status 40[0-9]' "$OUT"; then
        set -- browser
      fi
    fi
    if [ "$1" = browser ]; then
      echo "__CODEX_BROWSER__" >> "$OUT"
      # No browser in the VM: the URL is read from the output and opened on the iPhone.
      BROWSER=true codex login >> "$OUT" 2>&1 </dev/null; rc=$?
    fi
    echo "exit:$rc" > "$D/login.done"
    """#

    nonisolated static var writeLoginScript: String {
        "printf %s '\(Data(loginScript.utf8).base64EncodedString())' | base64 -d > \"$D/login.sh\"\n"
    }

    /// The CLI keeps its sign-in and sessions under CODEX_HOME on the VM disk (not the shared /root).
    nonisolated static let basePrelude = """
export PATH="/usr/local/bin:$PATH"
export HOME=/var/lib/cityiscoding-home
mkdir -p "$HOME" /var/cache/xdg /tmp
export TMPDIR=/tmp XDG_CACHE_HOME=/var/cache/xdg NO_COLOR=1
D="$HOME/.3012-codex"; mkdir -p "$D"; chmod 700 "$D"
""" + "\n"
    nonisolated static var prelude: String { basePrelude + AgentAccountStorage.exports(.codex) }

    public var isInstalled: Bool { if case .installed = status { return true } else { return false } }
    public var suggestedModels: [String] { ["default"] + extraModels.filter { $0 != "default" } }

    public func displayName(for id: String) -> String {
        id == "default" ? "Mặc định của tài khoản ChatGPT" : id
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
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 60"
        if command -v codex >/dev/null 2>&1; then
          printf 'version:%s\\n' "$($T codex --version 2>&1 | head -n 1)"
          printf 'login:%s\\n' "$($T codex login status 2>&1 | tr '\\n' ' ')"
        else
          echo missing
        fi
        """, timeout: 150)
        if result.code != 0, result.output.hasPrefix("[SSH]") || result.output.isEmpty {
            status = .failed("Không đọc được trạng thái Codex CLI (mất kết nối máy ảo).")
            return
        }
        let lines = result.output.components(separatedBy: "\n")
        guard let versionLine = lines.first(where: { $0.hasPrefix("version:") }) else {
            status = .notInstalled
            return
        }
        guard let version = CodexOutput.version(in: versionLine) else {
            status = .failed("codex --version lỗi: " + String(versionLine.dropFirst(8).prefix(200)))
            return
        }
        status = .installed(version: version)
        if let login = lines.first(where: { $0.hasPrefix("login:") }), let known = CodexOutput.signedIn(login) {
            signedIn = known
            let method = CodexOutput.signInMethod(String(login.dropFirst(6)))
            AgentAccountService.shared.note(.codex, info: known ? "đã đăng nhập" + (method.isEmpty ? "" : " · " + method) : "chưa đăng nhập")
        }
        if signedIn { AIAgentService.current?.upsertCodexProfile(models: suggestedModels) }
    }

    /// The newest release on GitHub with the digests of its static musl builds.
    /// Anonymous first; GitHub allows 60 anonymous API calls an hour per address, which a carrier NAT shares with
    /// many phones, so a refusal is retried with the signed-in GitHub account (if any).
    nonisolated static func latestRelease() async -> CodexOutput.Release? {
        await latestReleaseResult().release
    }

    nonisolated static func latestReleaseResult() async -> (release: CodexOutput.Release?, problem: String) {
        guard let url = URL(string: "https://api.github.com/repos/openai/codex/releases/latest") else { return (nil, "URL") }
        func fetch(_ token: String) async -> (Int, Data) {
            var request = URLRequest(url: url, timeoutInterval: 25)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
            if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (-1, Data()) }
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        var (status, data) = await fetch("")
        if status != 200 {
            let token = await MainActor.run { GitHubAccountService.shared.activeToken }
            if !token.isEmpty { (status, data) = await fetch(token) }
        }
        guard status == 200 else {
            let problem: String
            switch status {
            case -1: problem = "không kết nối được api.github.com"
            case 403, 429: problem = "GitHub giới hạn lượt gọi API từ mạng này (HTTP \(status)); đăng nhập GitHub trong app rồi thử lại"
            default: problem = "GitHub trả HTTP \(status)"
            }
            return (nil, problem)
        }
        guard let release = CodexOutput.release(fromAPI: data) else { return (nil, "bản phát hành không có gói musl kèm SHA-256") }
        return (release, "")
    }

    /// Installs (or updates to) the newest official release: download, SHA-256 check, unpack next to the older
    /// version, then switch the `codex` link (a failed update leaves the working version in place).
    public func install() async {
        guard !isInstalling, await vmReady() else { return }
        isInstalling = true
        defer { isInstalling = false }
        installLog = "Đang tìm bản Codex CLI mới nhất (github.com/openai/codex)…\n"
        let lookup = await Self.latestReleaseResult()
        guard let release = lookup.release else {
            installLog += "Không đọc được bản phát hành mới nhất từ GitHub: \(lookup.problem).\n"
            return
        }
        var cases = ""
        for (arch, asset) in release.assets.sorted(by: { $0.key < $1.key }) {
            cases += "  \(arch)) URL='\(asset.url)'; SHA=\(asset.sha256) ;;\n"
        }
        installLog += "Cài Codex CLI \(release.version) (gói ~115 MB, tải và giải nén trong máy ảo)…\n"
        let job = """
        V='\(release.version)'
        case "$(uname -m)" in
        \(cases)  *) echo "Codex CLI không có bản cho $(uname -m)"; exit 4 ;;
        esac
        if ! command -v curl >/dev/null 2>&1; then
          if command -v apk >/dev/null 2>&1 && [ -f /etc/alpine-release ]; then apk --wait 300 add --no-cache curl ca-certificates >/dev/null 2>&1
          elif command -v apt-get >/dev/null 2>&1; then apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends curl ca-certificates >/dev/null 2>&1
          fi
        fi
        DIR=/opt/cityiscoding-codex
        TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
        echo "Tải $(basename "$URL")…"
        curl -fL --retry 3 -s -o "$TMP/codex.tar.gz" "$URL" || { echo "Không tải được $URL"; exit 5; }
        echo "$SHA  $TMP/codex.tar.gz" | sha256sum -c - >/dev/null 2>&1 || { echo "Sai SHA256, huỷ cài."; exit 6; }
        echo "SHA256 khớp."
        mkdir -p "$DIR/$V.part" && tar -xzf "$TMP/codex.tar.gz" -C "$DIR/$V.part" || { echo "Giải nén lỗi."; rm -rf "$DIR/$V.part"; exit 7; }
        BIN=$(find "$DIR/$V.part" -maxdepth 2 -type f -name 'codex*' | head -n 1)
        [ -n "$BIN" ] || { echo "Gói không có chương trình codex."; rm -rf "$DIR/$V.part"; exit 7; }
        mv "$BIN" "$DIR/$V.part/codex" 2>/dev/null; chmod 755 "$DIR/$V.part/codex"
        "$DIR/$V.part/codex" --version >/dev/null 2>&1 || { echo "Bản tải về không chạy được trên máy ảo này."; rm -rf "$DIR/$V.part"; exit 8; }
        rm -rf "$DIR/$V"; mv "$DIR/$V.part" "$DIR/$V"
        mkdir -p /usr/local/bin; ln -sfn "$DIR/$V/codex" /usr/local/bin/codex
        # Older versions go once the new one runs.
        for old in "$DIR"/*; do [ "$old" = "$DIR/$V" ] || rm -rf "$old"; done
        codex --version 2>&1 | head -n 1
        """
        // Detached from SSH (output in files, polled): a dropped channel or the app in the background no longer
        // fails a download of this size half way.
        let start = Self.prelude + """
        printf %s '\(Data(job.utf8).base64EncodedString())' | base64 -d > "$D/install.sh"
        P=$(cat "$D/install.pid" 2>/dev/null)
        if [ -n "$P" ] && kill -0 "$P" 2>/dev/null && grep -qa 'install[.]sh' "/proc/$P/cmdline" 2>/dev/null; then echo running; exit 0; fi
        : > "$D/install.out"; : > "$D/install.done"
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh -c 'sh "$HOME/.3012-codex/install.sh" > "$HOME/.3012-codex/install.out" 2>&1; echo "exit:$?" > "$HOME/.3012-codex/install.done"' </dev/null >/dev/null 2>&1 &
        echo $! > "$D/install.pid"
        echo started
        """
        let started = await VMGuestSSH.shared.run(start, timeout: 60)
        guard started.output.contains("started") || started.output.contains("running") else {
            installLog += "Không khởi động được bước cài trong máy ảo: " + String(started.output.prefix(200)) + "\n"
            return
        }
        let begin = Date()
        var misses = 0
        var shown = 0
        while Date().timeIntervalSince(begin) < 45 * 60, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let poll = await VMGuestSSH.shared.run(Self.prelude + "cat \"$D/install.out\" 2>/dev/null | tail -c 4000; printf '\\n__INSTALL_DONE__:%s' \"$(cat \"$D/install.done\" 2>/dev/null)\"", timeout: 25)
            let raw = ClaudeCodeSSHService.stripANSI(poll.output)
            guard let marker = raw.range(of: "__INSTALL_DONE__:", options: .backwards) else {
                misses += 1
                if misses >= 40 { installLog += "Mất kết nối tới máy ảo trong lúc cài; bước cài vẫn chạy tiếp trong máy ảo, mở lại mục ChatGPT để xem.\n"; break }
                continue
            }
            misses = 0
            let text = String(raw[..<marker.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count != shown {
                installLog = String((installLog.components(separatedBy: "\n--\n").first ?? installLog) + "\n--\n" + text)
                shown = text.count
            }
            if !raw[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
        }
        await refreshStatus()
    }

    // MARK: - Sign-in (the CLI's own device code or browser flow)

    public enum LoginMethod { case deviceCode, browser }

    /// Device code first (works from anywhere); when OpenAI refuses device codes for the account / workspace, the same
    /// job continues with the CLI's browser sign-in, whose localhost:1455 callback is forwarded into the VM.
    public func beginLogin(method: LoginMethod = .deviceCode) async {
        guard !loggingIn else { return }
        loggingIn = true
        loginMethod = method
        loginURL = nil
        loginCode = ""
        loginMessage = "Đang chuẩn bị Codex CLI trong máy ảo…"
        guard await vmReady() else {
            loginMessage = "Máy ảo terminal chưa sẵn sàng: mở tab Terminal, đợi máy ảo khởi động rồi thử lại."
            loggingIn = false
            return
        }
        if !isInstalled { await refreshStatus() }
        if case .notInstalled = status { await install() }
        guard loggingIn else { return } // cancelled meanwhile
        guard isInstalled else {
            loginMessage = "Chưa cài được Codex CLI: xem nhật ký cài đặt trong mục ChatGPT."
            loggingIn = false
            return
        }
        loginMessage = method == .browser ? "Đang mở đăng nhập ChatGPT qua trình duyệt…" : "Đang xin mã đăng nhập từ OpenAI…"
        await stopLoginProcess()
        let script = Self.prelude + Self.writeLoginScript + """
        : > "$D/login.out"; : > "$D/login.done"
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh "$D/login.sh" \(method == .browser ? "browser" : "device") </dev/null >/dev/null 2>&1 &
        echo started
        """
        let started = await VMGuestSSH.shared.run(script, timeout: 30)
        guard started.output.contains("started") else {
            loginMessage = "Không khởi động được codex login: " + String(started.output.prefix(200))
            loggingIn = false
            return
        }
        loginTask?.cancel()
        loginTask = Task { await self.pollLogin() }
    }

    private func pollLogin() async {
        let startedAt = Date()
        switchedToBrowser = false
        var failures = 0
        while !Task.isCancelled, Date().timeIntervalSince(startedAt) < 20 * 60 {
            let result = await VMGuestSSH.shared.run(Self.prelude + "tail -c 6000 \"$D/login.out\"; printf '\\n__DONE__:%s' \"$(cat \"$D/login.done\" 2>/dev/null)\"", timeout: 25)
            let raw = ClaudeCodeSSHService.stripANSI(result.output)
            guard raw.contains("__DONE__:") else {
                failures += 1
                if failures >= 20 { loginMessage = "Mất kết nối tới máy ảo khi chờ đăng nhập."; loggingIn = false; return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            failures = 0
            let text = raw.components(separatedBy: "__DONE__:").first ?? ""
            let done = raw.components(separatedBy: "__DONE__:").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let browserStep = CodexOutput.browserStep(of: text)
            if browserStep != nil, !switchedToBrowser {
                // The device code was refused: the browser sign-in replaces it.
                switchedToBrowser = true
                loginCode = ""
                loginURL = nil
            }
            let current = browserStep ?? text
            if loginCode.isEmpty, browserStep == nil, let code = CodexOutput.deviceCode(in: current) {
                loginCode = code
                UIPasteboard.general.string = code
                loginMessage = "Mã đã được sao chép: dán vào trang OpenAI, xác nhận rồi quay lại app."
            }
            if loginURL == nil, let url = CodexOutput.loginURL(in: current) {
                // Browser sign-in: its redirect goes to the CLI's localhost port in the VM.
                await TerminalLoopbackBridge.prepare(for: url)
                loginURL = url
                if loginCode.isEmpty {
                    loginMessage = (switchedToBrowser && loginMethod == .deviceCode ? "Tài khoản chưa bật đăng nhập bằng mã thiết bị, nên Cityiscoding chuyển sang đăng nhập qua trình duyệt. " : "")
                        + "Đăng nhập ChatGPT trên trang vừa mở rồi quay lại app; Cityiscoding chờ Codex CLI xác nhận…"
                }
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            if !done.isEmpty {
                await finishLogin(output: text, exit: done)
                return
            }
            if loginURL == nil, Date().timeIntervalSince(startedAt) > 40 {
                let last = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
                loginMessage = last.isEmpty ? "Đang chờ Codex CLI…" : String(last.prefix(200))
            }
            loginWake = false
            for _ in 0..<5 {
                if loginWake || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        if !Task.isCancelled {
            await stopLoginProcess()
            loginMessage = "Hết thời gian chờ đăng nhập. Hãy thử lại."
        }
        loggingIn = false
    }

    /// Success is what `codex login status` says afterwards, not the login command's own words.
    private func finishLogin(output: String, exit: String) async {
        loginMessage = "Đang xác minh đăng nhập với Codex CLI…"
        await refreshStatus()
        loggingIn = false
        guard signedIn else {
            var tail = String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
            if tail.lowercased().contains("device") && (tail.lowercased().contains("not enabled") || tail.lowercased().contains("disabled")) {
                tail += "\n\nBật “device code login” trong Cài đặt › Bảo mật của ChatGPT (hoặc nhờ quản trị workspace), hoặc dùng “Đăng nhập qua trình duyệt”."
            } else if switchedToBrowser || output.contains(CodexOutput.browserMarker) {
                tail += "\n\nĐăng nhập qua trình duyệt cần Cityiscoding chạy nền tới khi trang báo thành công (Safari chuyển về localhost:1455 của máy ảo)."
            }
            loginMessage = "Codex CLI chưa đăng nhập (\(exit)). CLI báo: " + (tail.isEmpty ? "(không có gì)" : tail)
            return
        }
        loginSucceededCount += 1
        AIAgentService.current?.upsertCodexProfile(models: suggestedModels)
        loginMessage = "Đã đăng nhập ChatGPT cho Codex CLI."
    }

    public func cancelLogin() {
        loginTask?.cancel()
        loggingIn = false
        loginMessage = ""
        Task { await stopLoginProcess() }
    }

    private func stopLoginProcess() async {
        _ = await VMGuestSSH.shared.run("pkill -f '[c]odex login' 2>/dev/null; pkill -f '[.]3012-codex/login[.]sh' 2>/dev/null; true", timeout: 20)
    }

    public func logout() async {
        guard await vmReady() else { return }
        _ = await VMGuestSSH.shared.run(Self.prelude + "codex logout 2>&1 | tail -n 2", timeout: 120)
        signedIn = false
        loginMessage = "Đã đăng xuất ChatGPT khỏi Codex CLI."
    }

    /// Another account is active: forget what was known about the previous one and ask the CLI again.
    public func switchedAccount() async {
        cancelLogin()
        signedIn = UserDefaults.standard.bool(forKey: Self.accountKey("3012.codex.signedIn"))
        await refreshStatus()
    }

    // MARK: - Agent

    nonisolated public static let signInErrorCode = 401

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "Codex", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// `codex exec --json` in the open project folder: Codex reads, edits and runs with its own tools, its messages
    /// and tool calls stream into the chat and every file it changed becomes a diff card. `/plan` runs it read-only.
    public static func streamAgent(system: String, history: [AIChatTurn], model: String,
                                   emit: @escaping (String) -> Void) async throws {
        let service = CodexCLIService.shared
        guard await service.vmReady() else { throw error(1, "Máy ảo terminal chưa sẵn sàng.") }
        if !service.isInstalled { await service.refreshStatus() }
        guard service.isInstalled else {
            throw error(2, "Chưa cài Codex CLI. Mở Cấu hình AI › ChatGPT để cài và đăng nhập.")
        }
        let bridge = CursorCLIService.workspaceBridge
        let project = bridge?.guestDirectory().flatMap { $0.isEmpty ? nil : $0 }
        let planMode = AIAgentService.current?.planMode ?? false
        let hostRoot = project == nil ? nil : bridge?.hostRoot()
        var instructions = system
        if let project, !planMode {
            instructions = CursorCLIService.agentModePrompt(system: system, directory: project, agent: "OpenAI Codex")
        }
        var transcript: [String] = []
        if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(instructions) }
        for turn in history { transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text) }
        let b64 = Data(String(transcript.joined(separator: "\n\n").suffix(180_000)).utf8).base64EncodedString()
        let chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelArg = chosen.isEmpty || chosen == "default" ? "" : " -m " + SSHWorkspaceService.shellQuote(chosen)
        // The VM is the sandbox: Codex's own (Landlock / bubblewrap) may not exist in these kernels.
        let sandbox = planMode ? "read-only" : "danger-full-access"
        let directory = project.map { SSHWorkspaceService.shellQuote($0) } ?? "\"$HOME\""
        let id = "x" + String(UUID().uuidString.prefix(8)).lowercased()
        let probe = AIStreamProbe.current
        // POSIX sh has no pipefail: the exit code of codex is written to a file by the subshell.
        let runScript = prelude + """
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd \(directory) 2>/dev/null || cd /root
        ( codex exec --json --ephemeral --skip-git-repo-check --sandbox \(sandbox) -C "$(pwd)"\(modelArg) - < "$D/\(id).prompt" 2>"$D/\(id).err"; echo $? > "$D/\(id).rc" ) | tee "$D/last-run.jsonl"
        RC=$(cat "$D/\(id).rc" 2>/dev/null || echo 1)
        # Errors only matter when the run failed.
        [ "$RC" != 0 ] && tail -n 20 "$D/\(id).err"
        rm -f "$D/\(id).prompt" "$D/\(id).err" "$D/\(id).rc"; exit $RC
        """

        bridge?.saveEditors()
        let before: (files: [String: String], truncated: Bool) = await CopilotCLIService.snapshot(hostRoot)

        final class RunState {
            var buffer: [UInt8] = []
            var plain = ""
            var process: AlpineProcess?
            var reader = CodexOutput.EventReader()
            var errors = ""
            var toolLines: [String: String] = [:]
            var toolCount = 0
        }
        let state = RunState()
        func handle(_ line: String) {
            let clean = ClaudeCodeSSHService.stripANSI(line)
            guard let events = state.reader.read(clean) else {
                if !clean.trimmingCharacters(in: .whitespaces).isEmpty { state.plain += clean + "\n" }
                return
            }
            for event in events {
                switch event {
                case .text(let text):
                    emit(text)
                case .reasoning(let text):
                    probe?.addReasoning(text)
                case .toolStart(let callID, let name, let detail, let writes):
                    state.toolCount += 1
                    let lineID = "\(id)-\(state.toolCount)"
                    state.toolLines[callID] = lineID
                    CursorCLIService.activitySink?("\(name) \(detail)", false)
                    emit("\n\n" + (writes ? "✏️" : "🔧") + " `\(name)\(detail.isEmpty ? "" : " " + detail)`"
                        + AgentTimeline.toolTag(lineID) + "\n\n")
                case .toolEnd(let callID, let failed, let output):
                    CursorCLIService.activitySink?("", true)
                    if let lineID = state.toolLines[callID] {
                        CursorCLIService.resultSink?(lineID, AgentToolResult(failed: failed, output: output))
                    }
                case .error(let message):
                    state.errors += message + "\n"
                case .finished:
                    break
                }
            }
        }

        let transportCode: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                let process = VMGuestSSH.shared.startProcess(program: "/bin/sh", arguments: ["-c", runScript],
                                                             environment: ["TERM": "dumb", "NO_COLOR": "1"], cwd: project ?? "/root")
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
        // Whatever happened (finished, failed, stopped), changes already on disk are shown.
        if let hostRoot {
            bridge?.reloadFromDisk()
            let after = await CopilotCLIService.snapshot(hostRoot)
            let changes = await Task.detached(priority: .userInitiated) {
                CopilotCLIService.changedTexts(before: before, after: after, root: hostRoot)
            }.value
            for change in changes { CursorCLIService.editSink?(change.0, change.1, change.2) }
        }
        try Task.checkCancellation()

        let output = (state.errors + state.plain).trimmingCharacters(in: .whitespacesAndNewlines)
        // A turn Codex itself completed is a success, whatever the SSH channel reported when it closed.
        let succeeded = state.reader.completed && state.errors.isEmpty
        if !succeeded, !state.reader.sawText, CodexOutput.isAuthFailure(output) {
            service.signedIn = false
            throw error(signInErrorCode, "ChatGPT (Codex CLI) chưa đăng nhập.\n\n" + String(output.suffix(600)))
        }
        guard succeeded || (transportCode == 0 && state.errors.isEmpty) else {
            throw error(Int(transportCode == 0 ? 1 : transportCode),
                        output.isEmpty ? "Codex CLI thoát với mã \(transportCode)." : String(output.suffix(900)))
        }
        service.signedIn = true
        if !state.reader.sawText && state.toolCount == 0 {
            emit(output.isEmpty ? "(Codex CLI không trả về nội dung. Cập nhật Codex CLI trong Cấu hình AI rồi thử lại.)" : output)
        }
    }
}
