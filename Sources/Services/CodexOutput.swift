import Foundation

/// Reading what the official OpenAI Codex CLI prints (pure text, no I/O): `codex login` (device code or browser),
/// `codex login status`, `codex --version` and the JSON Lines of `codex exec --json`
/// (developers.openai.com/codex/noninteractive, checked 2026-12-03).
public enum CodexOutput {
    /// The page `codex login` asks to open: the device-code page, or the browser sign-in whose redirect goes to the
    /// CLI's own localhost callback when device codes are not enabled for the account.
    public static func loginURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://(?:auth\.openai\.com|chatgpt\.com|auth0\.openai\.com)/[^\s"'<>]*"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var raw = ns.substring(with: match.range)
        while let last = raw.last, ".,)".contains(last) { raw.removeLast() }
        return URL(string: raw)
    }

    /// The one-time code of the device flow ("ABCD-1234" style: two or three dash-separated groups).
    public static func deviceCode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z0-9]{4,6}(?:-[A-Z0-9]{4,6}){1,2})\b"#) else { return nil }
        func codes(_ line: String) -> [String] {
            let ns = line as NSString
            return regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
                .map { ns.substring(with: $0.range(at: 1)) }
                .filter { code in code.contains(where: \.isLetter) } // a date is not a code
        }
        // The CLI prints the code alone on its line; inside a sentence only something with a digit counts
        // (never words such as "DEVICE-CODE").
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let code = codes(line).first(where: { $0 == trimmed || $0.contains(where: \.isNumber) }) { return code }
        }
        return nil
    }

    /// Printed by Cityiscoding's sign-in job before it switches to the browser flow.
    public static let browserMarker = "__CODEX_BROWSER__"

    /// What the CLI printed after the switch to the browser sign-in, or nil while still on the device code.
    public static func browserStep(of text: String) -> String? {
        guard let range = text.range(of: browserMarker, options: .backwards) else { return nil }
        return String(text[range.upperBound...])
    }

    /// `codex login status` (codex-rs/cli/src/login.rs): "Logged in using ChatGPT" / "… access token" /
    /// "API key configured - sk-…" / "Not logged in". nil when the output says none of them.
    public static func signedIn(_ text: String) -> Bool? {
        let t = text.lowercased()
        if t.contains("not logged in") || t.contains("not signed in") { return false }
        if t.contains("logged in") || t.contains("signed in") || t.contains("api key configured") { return true }
        return nil
    }

    /// "Logged in using ChatGPT" → "ChatGPT" (how the CLI is signed in, never a token).
    public static func signInMethod(_ text: String) -> String {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().contains("api key configured") { return "API key" }
            if let range = trimmed.range(of: "Logged in using ", options: .caseInsensitive) {
                return String(trimmed[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            }
        }
        return ""
    }

    /// The account cannot use Codex without a sign-in, or the sign-in expired.
    public static func isAuthFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["not logged in", "please log in", "codex login", "401 unauthorized", "unauthorized", "token expired",
                "refresh token", "authentication required", "invalid api key"].contains { t.contains($0) }
    }

    /// "codex-cli 0.173.0" → "0.173.0".
    public static func version(in text: String) -> String? {
        guard let range = text.range(of: #"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    // MARK: - JSONL events (`codex exec --json`)

    public enum Event: Equatable {
        case text(String)
        case reasoning(String)
        case toolStart(id: String, name: String, detail: String, writes: Bool)
        case toolEnd(id: String, failed: Bool, output: String)
        case error(String)
        /// `turn.completed`: the turn ended normally.
        case finished
    }

    /// Reads the CLI's event lines: `thread.started`, `turn.started`, `item.started` / `item.updated` /
    /// `item.completed` (agent_message, reasoning, command_execution, file_change, mcp_tool_call, web_search,
    /// todo_list), `turn.completed`, `turn.failed` and `error`. Unknown items are skipped; a line that is not an event
    /// returns nil so the caller can treat it as plain text.
    public struct EventReader {
        public private(set) var sawEvent = false
        public private(set) var sawText = false
        public private(set) var completed = false
        private var started: Set<String> = []

        public init() {}

        public mutating func read(_ line: String) -> [Event]? {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = object["type"] as? String else { return nil }
            sawEvent = true
            switch type {
            case "turn.completed":
                completed = true
                return [.finished]
            case "turn.failed":
                let message = ((object["error"] as? [String: Any])?["message"] as? String) ?? "turn.failed"
                return [.error(message)]
            case "error":
                return [.error((object["message"] as? String) ?? "error")]
            case "item.started", "item.updated", "item.completed":
                guard let item = object["item"] as? [String: Any] else { return [] }
                return readItem(item, phase: type)
            default:
                return []
            }
        }

        private mutating func readItem(_ item: [String: Any], phase: String) -> [Event] {
            let id = item["id"] as? String ?? ""
            let kind = item["type"] as? String ?? item["item_type"] as? String ?? ""
            let done = phase == "item.completed"
            func string(_ key: String) -> String { item[key] as? String ?? "" }
            switch kind {
            case "agent_message", "assistant_message":
                guard done, !string("text").isEmpty else { return [] }
                defer { sawText = true }
                return [.text((sawText ? "\n\n" : "") + string("text"))]
            case "reasoning":
                guard done, !string("text").isEmpty else { return [] }
                return [.reasoning(string("text"))]
            case "command_execution":
                var events: [Event] = []
                if !started.contains(id) {
                    started.insert(id)
                    events.append(.toolStart(id: id, name: "shell", detail: Self.clip(string("command")), writes: false))
                }
                if done {
                    let code = (item["exit_code"] as? NSNumber)?.intValue
                    let failed = string("status") == "failed" || (code.map { $0 != 0 } ?? false)
                    events.append(.toolEnd(id: id, failed: failed, output: string("aggregated_output")))
                }
                return events
            case "file_change":
                // Reported once it is applied; the diff cards come from the files themselves.
                guard done, !started.contains(id) else { return [] }
                started.insert(id)
                let changes = item["changes"] as? [[String: Any]] ?? []
                let paths = changes.compactMap { change -> String? in
                    guard let path = change["path"] as? String else { return nil }
                    return ((change["kind"] as? String).map { $0 + " " } ?? "") + path
                }
                let failed = string("status") == "failed"
                return [.toolStart(id: id, name: "edit", detail: Self.clip(paths.joined(separator: ", ")), writes: true),
                        .toolEnd(id: id, failed: failed, output: paths.joined(separator: "\n"))]
            case "mcp_tool_call", "web_search":
                var events: [Event] = []
                if !started.contains(id) {
                    started.insert(id)
                    let name = kind == "web_search" ? "web_search" : [string("server"), string("tool")].filter { !$0.isEmpty }.joined(separator: ".")
                    events.append(.toolStart(id: id, name: name.isEmpty ? kind : name, detail: Self.clip(string("query")), writes: false))
                }
                if done { events.append(.toolEnd(id: id, failed: string("status") == "failed", output: "")) }
                return events
            case "error":
                return done ? [.error(string("message"))] : []
            default:
                return []
            }
        }

        static func clip(_ text: String) -> String {
            String(text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "`", with: "'").prefix(160))
        }
    }

    // MARK: - Release (GitHub API `repos/openai/codex/releases/latest`)

    public struct Release: Equatable {
        public let version: String
        /// Per `uname -m` (aarch64, x86_64): download URL and SHA-256 of the static musl build.
        public let assets: [String: (url: String, sha256: String)]

        public static func == (a: Release, b: Release) -> Bool {
            a.version == b.version && a.assets.keys.sorted() == b.assets.keys.sorted()
                && a.assets.allSatisfy { b.assets[$0.key]?.url == $0.value.url && b.assets[$0.key]?.sha256 == $0.value.sha256 }
        }
    }

    /// The version from the tag ("rust-v0.173.0") and the `codex-<arch>-unknown-linux-musl.tar.gz` assets with
    /// their published `sha256:` digests. Assets without a digest are left out (nothing unchecked is installed).
    public static func release(fromAPI data: Data) -> Release? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = object["tag_name"] as? String, let version = version(in: tag),
              let assets = object["assets"] as? [[String: Any]] else { return nil }
        var found: [String: (url: String, sha256: String)] = [:]
        for arch in ["aarch64", "x86_64"] {
            let name = "codex-\(arch)-unknown-linux-musl.tar.gz"
            guard let asset = assets.first(where: { ($0["name"] as? String) == name }),
                  let url = asset["browser_download_url"] as? String, url.hasPrefix("https://github.com/"),
                  let digest = asset["digest"] as? String, digest.hasPrefix("sha256:") else { continue }
            let sha = String(digest.dropFirst(7))
            guard sha.count == 64, sha.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            found[arch] = (url, sha)
        }
        return found.isEmpty ? nil : Release(version: version, assets: found)
    }
}
