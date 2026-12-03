import Foundation

/// Reading what the official Copilot CLI prints (pure text, no I/O): the device-login prompts, authentication
/// failures and the replies of its headless JSON-RPC server.
public enum CopilotOutput {
    public static func deviceURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://github\.com/login/device[^\s"'<>]*"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var raw = ns.substring(with: match.range)
        while let last = raw.last, ".,)".contains(last) { raw.removeLast() }
        return URL(string: raw)
    }

    public static func deviceCode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z0-9]{4}-[A-Z0-9]{4})\b"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    public static func loginLooksSucceeded(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["signed in successfully", "successfully authenticated", "logged in as", "already logged in",
                "you're all set", "you are all set", "authentication complete"].contains { t.contains($0) }
    }

    /// "System keychain unavailable. Store token in plaintext config file? (y/N)": a bare Enter means **no**, and
    /// the sign-in would be thrown away.
    public static func asksPlaintextStorage(_ text: String) -> Bool {
        text.lowercased().components(separatedBy: .newlines).contains { line in
            (line.contains("plaintext") || line.contains("plain text"))
                && (line.contains("y/n") || line.contains("(y") || line.contains("[y") || line.contains("?"))
        }
    }

    public static func asksForEnter(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("press enter") || t.contains("press any key") || t.contains("press return")
    }

    /// The CLI says it has no usable sign-in (not: the model or the network failed).
    public static func isAuthFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["no authentication information found", "not logged in", "not signed in", "authentication required",
                "bad credentials", "401 unauthorized", "failed to authenticate", "authentication failed",
                "run the '/login' command", "please log in"].contains { t.contains($0) }
    }

    public struct RPCReply {
        public let result: [String: Any]?
        public let error: String?
    }

    /// The reply with id 1 in the server's output (Content-Length framed JSON-RPC, or one JSON per line).
    public static func rpcReply(in output: String) -> RPCReply? {
        var bodies: [String] = []
        let parts = output.components(separatedBy: "Content-Length:")
        if parts.count > 1 {
            for part in parts.dropFirst() {
                if let start = part.firstIndex(of: "{") { bodies.append(String(part[start...])) }
            }
        } else {
            bodies = output.components(separatedBy: "\n").filter { $0.contains("\"jsonrpc\"") }
        }
        for raw in bodies {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // A body ends where its JSON ends; cut at the last brace if more text follows.
            let candidates = [text, text.lastIndex(of: "}").map { String(text[...$0]) } ?? text]
            for candidate in candidates {
                guard let data = candidate.data(using: .utf8),
                      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      (json["id"] as? Int) == 1 else { continue }
                let message = (json["error"] as? [String: Any])?["message"] as? String
                return RPCReply(result: json["result"] as? [String: Any], error: message)
            }
        }
        return nil
    }

    public struct Model: Equatable {
        public let id: String
        public let name: String
    }

    /// `models.list`: models whose policy is not enabled for the account are left out.
    public static func models(in result: [String: Any]) -> [Model]? {
        guard let models = result["models"] as? [[String: Any]] else { return nil }
        return models.compactMap { model in
            guard let id = model["id"] as? String, !id.isEmpty else { return nil }
            if let policy = model["policy"] as? [String: Any], let state = policy["state"] as? String,
               state.lowercased() != "enabled" { return nil }
            return Model(id: id, name: (model["name"] as? String) ?? id)
        }
    }

    /// Lets `copilot login` keep its token when there is no system keychain (the VM has none), without a prompt.
    /// `storeTokenPlaintext` is the CLI's own setting in `~/.copilot/settings.json`.
    public static let allowPlaintextStoreScript = #"""
H="${COPILOT_HOME:-$HOME/.copilot}"; S="$H/settings.json"; mkdir -p "$H"
if [ ! -s "$S" ] || [ "$(tr -d ' \n\r\t' < "$S")" = "{}" ]; then
  printf '{\n  "storeTokenPlaintext": true\n}\n' > "$S"
elif grep -q '"storeTokenPlaintext"' "$S"; then
  sed -i 's/"storeTokenPlaintext"[[:space:]]*:[[:space:]]*false/"storeTokenPlaintext": true/' "$S"
else
  awk 'x!=1 && sub(/\{/, "{\n  \"storeTokenPlaintext\": true,") {x=1} {print}' "$S" > "$S.tmp" && mv "$S.tmp" "$S"
fi
"""#

    // MARK: - JSONL events (`--output-format json`)

    public enum Event: Equatable {
        case text(String)
        case reasoning(String)
        case model(String)
        case toolStart(id: String, name: String, detail: String, writes: Bool)
        case toolEnd(id: String, failed: Bool, output: String)
        case error(String)
        /// The run's last line, `{"type":"result","exitCode":0,"usage":{…}}`: the CLI's own verdict on the turn.
        case finished(exitCode: Int)
    }

    /// Reads the CLI's event lines. The names follow the Copilot SDK's session events; anything unknown is skipped,
    /// and a line that is not an event returns nil so the caller can treat it as plain text.
    public struct EventReader {
        private var streamed: Set<String> = []
        public private(set) var sawEvent = false
        public private(set) var sawText = false
        /// The exit code the CLI reported in its `result` line, nil until that line arrives.
        public private(set) var reportedExitCode: Int?

        public init() {}

        public mutating func read(_ line: String) -> [Event]? {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = object["type"] as? String else { return nil }
            if type == "result" {
                // Not part of the answer: it used to be shown as text, and as the error when the transport's code
                // disagreed with it.
                sawEvent = true
                let code = (object["exitCode"] as? NSNumber)?.intValue ?? 0
                reportedExitCode = code
                return [.finished(exitCode: code)]
            }
            guard type.contains(".") else { return nil }
            sawEvent = true
            let body = object["data"] as? [String: Any] ?? object
            // Sub-agents' words are not part of the answer.
            let nested = object["agentId"] is String
            func string(_ key: String) -> String { body[key] as? String ?? "" }
            var events: [Event] = []
            switch type {
            case "assistant.message_delta" where !nested:
                streamed.insert(string("messageId"))
                if !string("deltaContent").isEmpty {
                    sawText = true
                    events.append(.text(string("deltaContent")))
                }
            case "assistant.message" where !nested:
                if !string("reasoningText").isEmpty { events.append(.reasoning(string("reasoningText"))) }
                if !streamed.contains(string("messageId")), !string("content").isEmpty {
                    events.append(.text((sawText ? "\n\n" : "") + string("content")))
                    sawText = true
                }
            case "assistant.reasoning_delta":
                events.append(.reasoning(string("deltaContent")))
            case "assistant.usage", "assistant.turn_start", "session.model_change":
                let model = string("model").isEmpty ? string("newModel") : string("model")
                if !model.isEmpty { events.append(.model(model)) }
            case "tool.execution_start":
                let name = string("toolName")
                let arguments = body["arguments"] as? [String: Any] ?? [:]
                let detail = ["path", "file_path", "filePath", "command", "pattern", "query", "url", "description", "intent"]
                    .lazy.compactMap { arguments[$0] as? String }.first ?? ""
                let lower = name.lowercased()
                events.append(.toolStart(id: string("toolCallId"), name: name.replacingOccurrences(of: " ", with: "_"),
                                         detail: String(detail.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "`", with: "'").prefix(160)),
                                         writes: ["write", "edit", "create", "patch", "replace", "delete"].contains { lower.contains($0) }))
            case "tool.execution_complete":
                let result = body["result"] as? [String: Any]
                let failure = body["error"] as? [String: Any]
                let output = (result?["detailedContent"] as? String) ?? (result?["content"] as? String)
                    ?? (failure?["message"] as? String) ?? ""
                events.append(.toolEnd(id: string("toolCallId"), failed: (body["success"] as? Bool) == false, output: output))
            case "session.error":
                events.append(.error(string("message")))
            default:
                // The CLI's names are not documented: anything that looks like the assistant speaking is the answer.
                let lower = type.lowercased()
                guard !nested, lower.contains("assistant") || lower.contains("message"),
                      !lower.contains("user"), !lower.contains("system"), !lower.contains("reasoning") else { break }
                let id = string("messageId")
                let isDelta = lower.contains("delta")
                if !isDelta, !id.isEmpty, streamed.contains(id) { break }
                let text = [string("deltaContent"), string("content"), string("text")].first { !$0.isEmpty } ?? ""
                if !text.isEmpty {
                    if isDelta { streamed.insert(id) }
                    events.append(.text((sawText && !isDelta ? "\n\n" : "") + text))
                    sawText = true
                }
            }
            return events
        }
    }
}
