import Foundation
import UIKit

/// Claude in the Alpine terminal → the 3012 agent.
///
/// Typing `claude` in Alpine runs a 3012 wrapper (`/usr/local/sbin/claude`, ahead of npm's `/usr/local/bin` in PATH):
///  1. the first time it installs the official package (`npm install -g @anthropic-ai/claude-code`) as asked;
///  2. if the real CLI runs it is started with the same arguments;
///  3. on iSH it cannot (32-bit x86 emulator; Claude Code ships x64/arm64 native binaries and needs Node ≥ 22), so the
///     wrapper explains that and offers `claude setup`: an API configuration written the way Claude Code itself reads
///     it (`~/.claude/settings.json` → `env.ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_MODEL`).
///
/// This service watches those files (and `export ANTHROPIC_…` lines in shell profiles) and turns a configuration into
/// an "Anthropic" provider of the agent. Only API keys / gateway tokens the user typed are used; Claude.ai sign-in
/// credentials (`~/.claude/.credentials.json`) are never read.
@MainActor
public final class ClaudeAlpineConfigService: ObservableObject {
    public static let shared = ClaudeAlpineConfigService()

    public struct Detected: Equatable {
        public var baseURL: String
        public var key: String
        public var model: String
        public var source: String

        var fingerprint: String {
            let digest = key.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
            return baseURL + "|" + model + "|" + String(digest, radix: 16)
        }
    }

    @Published public private(set) var detected: Detected?
    @Published public private(set) var statusText: String = ""
    @Published public var autoImport: Bool {
        didSet { UserDefaults.standard.set(autoImport, forKey: Keys.autoImport) }
    }

    private enum Keys {
        static let autoImport = "3012.claude.alpine.autoImport"
        static let imported = "3012.claude.alpine.importedFingerprint"
        static let profileID = "3012.claude.alpine.profileID"
    }

    private var timer: Timer?
    private var lastStamp = ""
    private var observers: [NSObjectProtocol] = []

    private init() {
        autoImport = UserDefaults.standard.object(forKey: Keys.autoImport) as? Bool ?? true
    }

    /// Called once Alpine has booted.
    public func start() {
        guard timer == nil else { return }
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in ClaudeAlpineConfigService.shared.scanIfChanged() }
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in ClaudeAlpineConfigService.shared.scanIfChanged() }
        })
    }

    // MARK: - Files

    private var dataRoot: URL { AlpineRuntimeService.shared.rootDirectory.appendingPathComponent("data", isDirectory: true) }

    private func candidateFiles() -> [(url: URL, kind: String)] {
        let fm = FileManager.default
        var out: [(URL, String)] = [
            (dataRoot.appendingPathComponent("root/.claude/settings.json"), "json"),
            (dataRoot.appendingPathComponent("root/.claude/settings.local.json"), "json")
        ]
        for name in [".profile", ".ashrc", ".bashrc", ".zshrc", ".bash_profile"] {
            out.append((dataRoot.appendingPathComponent("root/" + name), "shell"))
        }
        let profileD = dataRoot.appendingPathComponent("etc/profile.d", isDirectory: true)
        if let names = try? fm.contentsOfDirectory(atPath: profileD.path) {
            for name in names.sorted() where name.hasSuffix(".sh") {
                out.append((profileD.appendingPathComponent(name), "shell"))
            }
        }
        return out
    }

    private func stamp() -> String {
        candidateFiles().map { file in
            let attrs = try? FileManager.default.attributesOfItem(atPath: file.url.path)
            let date = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
            return "\(date):\(size)"
        }.joined(separator: ",")
    }

    private func scanIfChanged() {
        guard AlpineRuntimeService.shared.state == .ready, UIApplication.shared.applicationState == .active else { return }
        let current = stamp()
        guard current != lastStamp else { return }
        scan()
    }

    public func scan() {
        lastStamp = stamp()
        var env: [String: String] = [:]
        var source = ""
        // Shell profiles first, settings.json wins (that is what Claude Code applies last).
        for file in candidateFiles().reversed() {
            guard let data = try? Data(contentsOf: file.url), data.count < 512 * 1024 else { continue }
            let found = file.kind == "json" ? Self.parseSettings(data) : Self.parseShell(String(decoding: data, as: UTF8.self))
            guard !found.isEmpty else { continue }
            for (key, value) in found { env[key] = value }
            source = "/" + file.url.path.replacingOccurrences(of: dataRoot.path + "/", with: "")
        }
        let key = (env["ANTHROPIC_AUTH_TOKEN"] ?? env["ANTHROPIC_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            detected = nil
            statusText = ""
            return
        }
        var base = (env["ANTHROPIC_BASE_URL"] ?? "https://api.anthropic.com").trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        // Claude Code appends /v1/messages to ANTHROPIC_BASE_URL; the agent's Anthropic base includes /v1.
        if !base.lowercased().hasSuffix("/v1") { base += "/v1" }
        let model = (env["ANTHROPIC_MODEL"] ?? env["ANTHROPIC_DEFAULT_SONNET_MODEL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let found = Detected(baseURL: base, key: key, model: model, source: source)
        detected = found
        if autoImport, UserDefaults.standard.string(forKey: Keys.imported) != found.fingerprint {
            importIntoAgent()
        } else if statusText.isEmpty {
            statusText = "Đã thấy cấu hình Claude trong \(found.source)."
        }
    }

    static func parseSettings(_ data: Data) -> [String: String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = object["env"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in env where key.hasPrefix("ANTHROPIC_") {
            if let text = value as? String { out[key] = text }
        }
        return out
    }

    static func parseShell(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard line.hasPrefix("ANTHROPIC_"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            guard key.allSatisfy({ $0.isUppercase || $0 == "_" || $0.isNumber }) else { continue }
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let first = value.first, first == "\"" || first == "'" {
                value.removeFirst()
                if let close = value.firstIndex(of: first) { value = String(value[..<close]) }
            } else if let space = value.firstIndex(where: { $0 == " " || $0 == ";" }) {
                value = String(value[..<space])
            }
            // `$VAR` references cannot be resolved here.
            guard !value.isEmpty, !value.contains("$") else { continue }
            out[key] = value
        }
        return out
    }

    // MARK: - Agent

    /// Creates / updates the "Claude (Alpine)" provider of the agent from the detected configuration.
    public func importIntoAgent() {
        guard let found = detected else { return }
        guard let agent = AIAgentService.current else {
            statusText = "Agent chưa sẵn sàng; sẽ thử lại."
            return
        }
        let id = agent.upsertClaudeAlpineProfile(existingID: UserDefaults.standard.string(forKey: Keys.profileID).flatMap(UUID.init(uuidString:)),
                                                 baseURL: found.baseURL, key: found.key, model: found.model)
        UserDefaults.standard.set(id.uuidString, forKey: Keys.profileID)
        UserDefaults.standard.set(found.fingerprint, forKey: Keys.imported)
        let host = URL(string: found.baseURL)?.host ?? found.baseURL
        statusText = "Đã thêm Claude (\(host)) vào Agent từ \(found.source)."
        Task { await agent.refreshModels(for: id, announceChanges: false) }
    }

    // MARK: - The `claude` command inside Alpine

    static let shimMarker = "3012-shim-claude v1"

    /// Installed after each boot by `AlpineShims` (guest side; the runtime itself is untouched).
    static var shimInstallCommand: String {
        #"""
        if ! grep -q '\#(shimMarker)' /usr/local/sbin/claude 2>/dev/null; then
        mkdir -p /usr/local/sbin
        cat > /usr/local/sbin/claude <<'3012_CLAUDE_EOF'
        #!/bin/sh
        # \#(shimMarker) — written by the 3012 app. Delete this file to remove the wrapper.
        STATE="$HOME/.3012"
        mkdir -p "$STATE"
        find_real() {
          for c in /usr/local/bin/claude /usr/bin/claude "$(npm prefix -g 2>/dev/null)/bin/claude"; do
            [ -n "$c" ] && [ -x "$c" ] && [ "$c" != "/usr/local/sbin/claude" ] && { echo "$c"; return 0; }
          done
          return 1
        }
        setup() {
          echo "Thiết lập Claude bằng API (giống cấu hình của Claude Code: ~/.claude/settings.json)."
          echo "Setting up Claude through the API (same file Claude Code reads)."
          printf "Base URL [https://api.anthropic.com]: "
          read -r BASE
          [ -n "$BASE" ] || BASE="https://api.anthropic.com"
          printf "API key / token: "
          stty -echo 2>/dev/null
          read -r KEY
          stty echo 2>/dev/null
          echo
          if [ -z "$KEY" ]; then echo "Đã hủy (chưa nhập key)."; return 1; fi
          printf "Model (Enter = mặc định / default): "
          read -r MODEL
          mkdir -p "$HOME/.claude"
          F="$HOME/.claude/settings.json"
          if command -v node >/dev/null 2>&1 && node -e "process.exit(0)" 2>/dev/null; then
            BASE="$BASE" KEY="$KEY" MODEL="$MODEL" F="$F" node -e '
              const fs = require("fs"); let s = {};
              try { s = JSON.parse(fs.readFileSync(process.env.F, "utf8")); } catch (e) {}
              s.env = Object.assign({}, s.env || {});
              s.env.ANTHROPIC_BASE_URL = process.env.BASE;
              s.env.ANTHROPIC_AUTH_TOKEN = process.env.KEY;
              if (process.env.MODEL) s.env.ANTHROPIC_MODEL = process.env.MODEL;
              fs.writeFileSync(process.env.F, JSON.stringify(s, null, 2) + "\n", { mode: 0o600 });'
          else
            esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
            {
              printf '{\n  "env": {\n    "ANTHROPIC_BASE_URL": "%s",\n    "ANTHROPIC_AUTH_TOKEN": "%s"' "$(esc "$BASE")" "$(esc "$KEY")"
              [ -n "$MODEL" ] && printf ',\n    "ANTHROPIC_MODEL": "%s"' "$(esc "$MODEL")"
              printf '\n  }\n}\n'
            } > "$F"
          fi
          chmod 600 "$F" 2>/dev/null
          echo "Đã lưu $F. App 3012 sẽ tự nhận cấu hình này trong Agent sau vài giây."
          echo "Saved. The 3012 agent picks this configuration up within a few seconds."
        }
        case "$1" in
          setup|login|/login|--setup) setup; exit $? ;;
          auth) [ "$2" = "login" ] && { setup; exit $?; } ;;
        esac
        REAL="$(find_real)"
        if [ -z "$REAL" ] && [ ! -f "$STATE/claude-install-tried" ]; then
          touch "$STATE/claude-install-tried"
          if command -v npm >/dev/null 2>&1; then
            echo "Đang cài Claude Code: npm install -g @anthropic-ai/claude-code …"
            npm install -g @anthropic-ai/claude-code 2>&1 | tee "$STATE/claude-install.log" | tail -n 15
            REAL="$(find_real)"
          else
            echo "Chưa có npm. Mở terminal ➕ → Bộ công cụ lập trình… → Node.js + npm, rồi gõ lại claude."
          fi
        fi
        if [ -n "$REAL" ] && "$REAL" --version >/dev/null 2>&1; then
          exec "$REAL" "$@"
        fi
        echo
        echo "Claude Code không chạy được trong Alpine của 3012: trình giả lập iSH là x86 32-bit, còn Claude Code chỉ có"
        echo "bản native x64/arm64 và cần Node ≥ 22 (npm báo: Unsupported platform linux ia32)."
        echo "Claude Code cannot run in this Alpine: iSH emulates 32-bit x86, Claude Code ships x64/arm64 binaries only."
        echo
        echo "Cách dùng Claude trong 3012 / Ways to use Claude in 3012:"
        echo "  • claude setup  — nhập Base URL + API key (lưu vào ~/.claude/settings.json); Agent của app tự nhận."
        echo "  • Agent → Claude Code (SSH) — chạy Claude Code chính thức trên máy chủ SSH của bạn (đăng nhập tài khoản)."
        if [ -t 0 ] && [ ! -f "$HOME/.claude/settings.json" ]; then
          printf "Thiết lập bằng API key ngay bây giờ? / Set up with an API key now? [y/N] "
          read -r ANSWER
          case "$ANSWER" in y|Y|yes|co|có) setup ;; esac
        fi
        exit 1
        3012_CLAUDE_EOF
        chmod 755 /usr/local/sbin/claude
        fi
        """#
    }
}
