import Foundation
import UIKit

/// GitHub's models (Grok, GPT, Claude, Gemini… as offered by the user's Copilot plan) through the **official GitHub
/// Copilot CLI** (`@github/copilot`) inside the terminal VM.
///
/// GitHub Models (the old REST inference API) was retired, so the supported way for a third-party app is the CLI:
/// it signs in by itself (`copilot login`, GitHub's device flow: the app only shows the link and code) or reads a
/// token from `COPILOT_GITHUB_TOKEN`. Cityiscoding never uses Copilot's or VS Code's OAuth client and never talks to
/// Copilot's private endpoints. The account token is handed to the CLI only when it is a kind the CLI documents
/// (fine-grained PAT with "Copilot Requests", or a GitHub OAuth / app user token); classic `ghp_` tokens are not.
@MainActor
public final class CopilotCLIService: ObservableObject {
    public static let shared = CopilotCLIService()

    public enum Status: Equatable {
        case unknown
        case checking
        case vmNotReady
        case notInstalled
        case installed(version: String)
        case failed(String)
    }

    /// The Copilot plan the user bought: decides which models are suggested first (GitHub decides real access).
    public enum Plan: String, CaseIterable, Identifiable {
        case free, pro, proPlus, business, enterprise
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .free: return "Copilot Free"
            case .pro: return "Copilot Pro"
            case .proPlus: return "Copilot Pro+"
            case .business: return "Copilot Business"
            case .enterprise: return "Copilot Enterprise"
            }
        }
    }

    @Published public private(set) var status: Status = .unknown
    @Published public private(set) var installLog = ""
    @Published public private(set) var isInstalling = false
    @Published public private(set) var models: [String] = []
    @Published public private(set) var loginURL: URL?
    @Published public private(set) var loginCode = ""
    @Published public private(set) var loginMessage = ""
    @Published public private(set) var loggingIn = false
    @Published public var plan: Plan = Plan(rawValue: UserDefaults.standard.string(forKey: "3012.copilot.plan") ?? "") ?? .pro {
        didSet {
            UserDefaults.standard.set(plan.rawValue, forKey: "3012.copilot.plan")
            AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        }
    }
    /// Give the CLI the GitHub account token of the app (only supported token kinds).
    @Published public var useAccountToken: Bool = UserDefaults.standard.object(forKey: "3012.copilot.useAccountToken") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useAccountToken, forKey: "3012.copilot.useAccountToken") }
    }
    /// Set after the CLI's own sign-in finished (the app does not read the CLI's credentials).
    @Published public private(set) var signedInByCLI: Bool = UserDefaults.standard.bool(forKey: "3012.copilot.cliSignedIn") {
        didSet { UserDefaults.standard.set(signedInByCLI, forKey: "3012.copilot.cliSignedIn") }
    }

    private var loginTask: Task<Void, Never>?
    private static let modelsKey = "3012.copilot.models"
    /// Grok first: what the user asked for after signing in to GitHub. Replaced by the CLI's own `--model` choices
    /// as soon as it is installed (these IDs follow GitHub's naming and may differ per account).
    static let seedModels = ["grok-4.7", "grok-4.6", "grok-4.5", "grok-code-fast-1"]

    private init() {
        models = UserDefaults.standard.stringArray(forKey: Self.modelsKey) ?? []
    }

    /// The standalone binary is installed and upgraded by the app (button "Cài / cập nhật"); the CLI's own
    /// auto-update is off because on Alpine it drops packages into ~/.cache/copilot/pkg that fail to load
    /// (github/copilot-cli#3696, and the Node-API errors seen with the npm package on Alpine).
    nonisolated static let prelude = "export PATH=\"/usr/local/bin:$HOME/.local/bin:$PATH\"; export COPILOT_AUTO_UPDATE=false; D=\"$HOME/.3012-copilot\"; mkdir -p \"$D\"; chmod 700 \"$D\"\n"

    /// The account token when the CLI accepts its kind: fine-grained PAT, OAuth app token or GitHub App user token.
    public var accountTokenKind: String? {
        let token = GitHubAccountService.shared.activeToken
        if token.hasPrefix("github_pat_") { return "fine-grained PAT" }
        if token.hasPrefix("gho_") { return "OAuth token" }
        if token.hasPrefix("ghu_") { return "GitHub App user token" }
        return nil
    }

    public var accountTokenUnsupported: Bool {
        let token = GitHubAccountService.shared.activeToken
        return !token.isEmpty && accountTokenKind == nil
    }

    public var canAnswer: Bool {
        if case .installed = status { return signedInByCLI || (useAccountToken && accountTokenKind != nil) }
        return false
    }

    /// Models in the order the plan makes sense: Grok first, then the rest; Free only suggests the included ones.
    public var suggestedModels: [String] {
        var list = models.isEmpty ? Self.seedModels : models
        if plan == .free {
            let included = ["mini", "haiku", "grok-code-fast", "gpt-4.1", "gpt-4o", "flash"]
            let filtered = list.filter { id in included.contains { id.lowercased().contains($0) } }
            if !filtered.isEmpty { list = filtered }
        }
        let grok = list.filter { $0.lowercased().contains("grok") }
        return grok + list.filter { !$0.lowercased().contains("grok") }
    }

    // MARK: - Status / install

    private func vmReady() async -> Bool {
        guard await AlpineRuntimeService.shared.prepare(), VMGuestSSH.shared.isConnected else {
            status = .vmNotReady
            return false
        }
        return true
    }

    public func refreshStatus() async {
        guard await vmReady() else { return }
        status = .checking
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 40"
        if command -v copilot >/dev/null 2>&1; then
          printf 'path:%s\\n' "$(readlink -f "$(command -v copilot)")"
          printf 'version:%s\\n' "$($T copilot --version 2>&1 | head -n 1)"
          $T copilot --help 2>/dev/null | tr '\\n' ' ' | grep -o -- '--model[^)]*)' | head -n 1
        else
          echo missing
        fi
        """, timeout: 120)
        let output = result.output
        if result.code != 0, output.hasPrefix("[SSH]") || output.isEmpty {
            status = .failed("Không đọc được trạng thái Copilot CLI (kết nối máy ảo bị ngắt). Thử lại.")
            return
        }
        if output.contains("missing") && !output.contains("version:") {
            status = .notInstalled
            return
        }
        // The npm build runs on Alpine's Node and fails with Node-API errors: replace it with the standalone binary.
        if output.contains("node_modules") || output.contains("has not been loaded") || output.contains("cliUserArgs") {
            installLog = "Bản Copilot CLI hiện có là gói npm, không chạy được trên Node của Alpine (lỗi Node-API). Bấm “Cài Copilot CLI chính thức” để thay bằng bản chạy độc lập linuxmusl-arm64.\n"
            status = .notInstalled
            return
        }
        let version = output.components(separatedBy: "\n").first { $0.hasPrefix("version:") }.map { String($0.dropFirst(8)) } ?? ""
        if version.lowercased().contains("error") || version.lowercased().contains("not found") {
            status = .failed("copilot --version lỗi: " + String(version.prefix(200)))
            return
        }
        status = .installed(version: version.trimmingCharacters(in: .whitespaces))
        let found = Self.parseModelChoices(output)
        if !found.isEmpty {
            models = found
            UserDefaults.standard.set(found, forKey: Self.modelsKey)
            AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        }
    }

    /// `--model <model>  … (choices: "a", "b", …)` from `copilot --help`.
    nonisolated static func parseModelChoices(_ help: String) -> [String] {
        guard let range = help.range(of: "choices:") else { return [] }
        let tail = help[range.upperBound...].prefix(4000)
        let end = tail.firstIndex(of: ")") ?? tail.endIndex
        let list = tail[..<end]
        guard let regex = try? NSRegularExpression(pattern: #""([A-Za-z0-9._:/-]+)""#) else { return [] }
        let text = String(list)
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    /// The official standalone binary from github/copilot-cli releases (what install.sh does), picked for the VM's
    /// libc: `copilot-linuxmusl-arm64.tar.gz` on Alpine. Checked against the release's SHA256SUMS.txt. It does not
    /// need Node; an old npm install is removed so it cannot shadow the binary.
    public func install() async {
        guard !isInstalling, await vmReady() else { return }
        isInstalling = true
        defer { isInstalling = false }
        installLog = "Đang cài GitHub Copilot CLI (bản chạy độc lập chính thức từ github/copilot-cli) trong máy ảo…\n"
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        # apk may be busy (toolchain provisioning): wait for its lock instead of failing.
        n=0
        until apk --wait 300 add --no-cache curl tar git ripgrep util-linux-misc >/tmp/3012-apk.log 2>&1; do
          n=$((n+1)); [ $n -ge 3 ] && { tail -n 4 /tmp/3012-apk.log; break; }; sleep 10
        done
        case "$(uname -m)" in aarch64|arm64) ARCH=arm64 ;; x86_64|amd64) ARCH=x64 ;; *) echo "Kiến trúc không hỗ trợ: $(uname -m)"; exit 4 ;; esac
        PLAT=linux
        if [ -f /etc/alpine-release ] || ldd --version 2>&1 | grep -qi musl; then PLAT=linuxmusl; fi
        NAME="copilot-$PLAT-$ARCH.tar.gz"
        BASE="https://github.com/github/copilot-cli/releases/latest/download"
        TMP=$(mktemp -d)
        echo "Tải $NAME…"
        curl -fL --retry 3 -s -o "$TMP/$NAME" "$BASE/$NAME" || { echo "Không tải được $BASE/$NAME"; rm -rf "$TMP"; exit 5; }
        if curl -fsL --retry 3 -o "$TMP/SHA256SUMS.txt" "$BASE/SHA256SUMS.txt"; then
          (cd "$TMP" && awk -v n="$NAME" '$2==n || $2=="*"n' SHA256SUMS.txt | grep -q . && awk -v n="$NAME" '$2==n || $2=="*"n' SHA256SUMS.txt | sed 's/ \\*/  /' | sha256sum -c -) >/dev/null 2>&1 || { echo "Sai SHA256 của $NAME, huỷ cài."; rm -rf "$TMP"; exit 6; }
          echo "SHA256 khớp."
        fi
        tar -tzf "$TMP/$NAME" >/dev/null 2>&1 || { echo "Tệp tải về hỏng."; rm -rf "$TMP"; exit 7; }
        npm uninstall -g @github/copilot >/dev/null 2>&1
        rm -f /usr/local/bin/copilot
        rm -rf "$HOME/.cache/copilot/pkg"
        mkdir -p /usr/local/bin
        tar -xz -C /usr/local/bin -f "$TMP/$NAME" && chmod +x /usr/local/bin/copilot
        rm -rf "$TMP"
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 60"
        $T /usr/local/bin/copilot --version 2>&1 | head -n 3
        """, timeout: 30 * 60)
        installLog += ClaudeCodeSSHService.stripANSI(result.output)
        await refreshStatus()
    }

    // MARK: - Sign-in (the CLI's own device flow)

    public func beginLogin() async {
        guard !loggingIn, await vmReady() else { return }
        if case .notInstalled = status { await install() }
        loggingIn = true
        loginURL = nil
        loginCode = ""
        loginMessage = ""
        let script = Self.prelude + """
        : > "$D/login.out"; : > "$D/login.done"
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh -c 'script -qfc "copilot login" /dev/null >> "$HOME/.3012-copilot/login.out" 2>&1 </dev/null; echo "exit:$?" > "$HOME/.3012-copilot/login.done"' </dev/null >/dev/null 2>&1 &
        echo started
        """
        let started = await VMGuestSSH.shared.run(script, timeout: 30)
        guard started.output.contains("started") else {
            loginMessage = "Không khởi động được copilot login: " + String(started.output.prefix(200))
            loggingIn = false
            return
        }
        loginTask?.cancel()
        loginTask = Task { await self.pollLogin() }
    }

    private func pollLogin() async {
        var rounds = 0
        var sshFailures = 0
        while !Task.isCancelled, rounds < 400 {
            rounds += 1
            let result = await VMGuestSSH.shared.run(Self.prelude + "tail -c 6000 \"$D/login.out\"; printf '\\n__DONE__:%s' \"$(cat \"$D/login.done\" 2>/dev/null)\"", timeout: 30)
            let text = ClaudeCodeSSHService.stripANSI(result.output)
            // A dropped SSH channel is not the end of `copilot login` (it keeps running detached in the VM).
            guard text.contains("__DONE__:") else {
                sshFailures += 1
                if sshFailures >= 20 {
                    loginMessage = "Mất kết nối tới máy ảo khi chờ đăng nhập: " + String(text.prefix(200))
                    loggingIn = false
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            sshFailures = 0
            if loginURL == nil, let url = Self.findDeviceURL(in: text) {
                loginURL = url
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            if loginCode.isEmpty, let code = Self.findDeviceCode(in: text) {
                loginCode = code
                UIPasteboard.general.string = code
            }
            let done = text.components(separatedBy: "__DONE__:").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !done.isEmpty {
                let ok = done == "exit:0" && !text.lowercased().contains("error")
                signedInByCLI = ok || signedInByCLI
                loginMessage = ok ? "Đã đăng nhập GitHub Copilot." : "copilot login kết thúc: " + String(text.components(separatedBy: "__DONE__:").first?.suffix(300) ?? "")
                loggingIn = false
                if ok { AIAgentService.current?.upsertCopilotProfile(models: suggestedModels) }
                return
            }
            if rounds == 12, loginURL == nil {
                loginMessage = "Chưa thấy mã thiết bị từ Copilot CLI. CLI báo: " + String(text.suffix(300))
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        loggingIn = false
    }

    public func cancelLogin() {
        loginTask?.cancel()
        loggingIn = false
        Task { _ = await VMGuestSSH.shared.run("pkill -f 'copilot login' 2>/dev/null; true", timeout: 20) }
    }

    nonisolated static func findDeviceURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://github\.com/login/device[^\s"'<>]*"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return URL(string: ns.substring(with: match.range))
    }

    nonisolated static func findDeviceCode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z0-9]{4}-[A-Z0-9]{4})\b"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    // MARK: - Agent

    /// Writes the account token for the CLI (0600, inside the user's own VM) when it is a supported kind.
    private func tokenExport() async -> String {
        guard useAccountToken, accountTokenKind != nil else {
            _ = await VMGuestSSH.shared.run(Self.prelude + "rm -f \"$D/token\"", timeout: 20)
            return ""
        }
        let b64 = Data(GitHubAccountService.shared.activeToken.utf8).base64EncodedString()
        _ = await VMGuestSSH.shared.run(Self.prelude + "umask 077; printf %s '\(b64)' | base64 -d > \"$D/token\"", timeout: 20)
        return "[ -s \"$D/token\" ] && export COPILOT_GITHUB_TOKEN=\"$(cat \"$D/token\")\" GH_TOKEN=\"$(cat \"$D/token\")\"\n"
    }

    /// One answer from `copilot -p` (no tool permissions: the reply comes back as text, file edits as the app's
    /// `<file_edit>` blocks, reviewed in the chat like every other model).
    public static func answerForAgent(system: String, history: [AIChatTurn], model: String) async throws -> String {
        let service = CopilotCLIService.shared
        guard await service.vmReady() else {
            throw NSError(domain: "Copilot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Máy ảo terminal chưa sẵn sàng."])
        }
        if case .installed = service.status {} else { await service.refreshStatus() }
        guard case .installed = service.status else {
            throw NSError(domain: "Copilot", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa cài GitHub Copilot CLI. Mở Cấu hình AI › GitHub Copilot để cài và đăng nhập."])
        }
        var transcript: [String] = []
        if !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(system) }
        for turn in history {
            transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text)
        }
        let prompt = String(transcript.joined(separator: "\n\n").suffix(180_000))
        let b64 = Data(prompt.utf8).base64EncodedString()
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelArg = trimmed.isEmpty || trimmed == "default" ? "" : " --model " + SSHWorkspaceService.shellQuote(trimmed)
        let export = await service.tokenExport()
        let id = "q" + String(UUID().uuidString.prefix(8)).lowercased()
        let script = prelude + export + """
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd /workspace 2>/dev/null || cd "$HOME"
        copilot -p "$(cat "$D/\(id).prompt")"\(modelArg) --no-color 2>&1
        RC=$?; rm -f "$D/\(id).prompt"; exit $RC
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 30 * 60)
        let text = cleanOutput(ClaudeCodeSSHService.stripANSI(result.output))
        guard result.code == 0 else {
            let lower = text.lowercased()
            var hint = ""
            if lower.contains("unknown option") && lower.contains("no-color") {
                // Older CLI without --no-color: retry plain.
                let retry = await VMGuestSSH.shared.run(prelude + export + """
                printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
                cd /workspace 2>/dev/null || cd "$HOME"
                copilot -p "$(cat "$D/\(id).prompt")"\(modelArg) 2>&1
                RC=$?; rm -f "$D/\(id).prompt"; exit $RC
                """, timeout: 30 * 60)
                if retry.code == 0 { return cleanOutput(ClaudeCodeSSHService.stripANSI(retry.output)) }
            }
            if lower.contains("login") || lower.contains("authenticat") || lower.contains("unauthorized") {
                hint = "\n\nCopilot CLI chưa đăng nhập: mở Cấu hình AI › GitHub Copilot › Đăng nhập (hoặc dùng fine-grained PAT có quyền Copilot Requests)."
            } else if lower.contains("model") && (lower.contains("not available") || lower.contains("not supported") || lower.contains("invalid")) {
                hint = "\n\nGói Copilot của bạn không có model `\(trimmed)`. Chọn model khác hoặc đổi gói trong Cấu hình AI."
            }
            throw NSError(domain: "Copilot", code: Int(result.code), userInfo: [NSLocalizedDescriptionKey: String(text.suffix(900)) + hint])
        }
        return text
    }

    /// Drops the usage summary the CLI prints after the answer.
    nonisolated static func cleanOutput(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("total usage est") || t.hasPrefix("total duration") || t.hasPrefix("usage by model")
        }) {
            lines.removeSubrange(start...)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Called after a GitHub sign-in in the app: GitHub's models (Grok first) show up as an agent right away.
    public func githubAccountSignedIn() {
        AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        Task { if VMGuestSSH.shared.isConnected { await refreshStatus() } }
    }
}
