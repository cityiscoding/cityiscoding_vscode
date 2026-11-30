import Foundation

/// What a tool step returned, kept with the reply so it can be read under the step.
public struct AgentToolResult: Codable, Equatable {
    public var failed: Bool
    public var output: String

    public init(failed: Bool, output: String) {
        self.failed = failed
        self.output = Self.clipped(output)
    }

    /// Keeps the start and the end of a long output: errors are usually at the end.
    public static func clipped(_ text: String, limit: Int = 4000) -> String {
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        guard clean.count > limit else { return clean }
        return String(clean.prefix(limit * 3 / 8)) + "\n… (đã lược \(clean.count - limit) ký tự) …\n" + String(clean.suffix(limit * 5 / 8))
    }

    /// "file:line text" for entries that name a file, otherwise the strings inside; "N kết quả" when there are none.
    static func readable(_ value: Any, limit: Int = 40) -> [String] {
        var lines: [String] = []
        var largestList = 0
        func walk(_ value: Any, depth: Int) {
            guard depth < 6, lines.count < limit else { return }
            if let text = value as? String {
                if !text.isEmpty { lines.append(text) }
            } else if let list = value as? [Any] {
                largestList = max(largestList, list.count)
                for item in list { walk(item, depth: depth + 1) }
            } else if let object = value as? [String: Any] {
                if let file = (object["file"] as? String) ?? (object["path"] as? String) ?? (object["name"] as? String) {
                    let number = (object["line"] as? NSNumber) ?? (object["lineNumber"] as? NSNumber)
                    let text = (object["text"] as? String) ?? (object["content"] as? String) ?? ""
                    var line = file + (number.map { ":\($0.intValue)" } ?? "")
                    if !text.isEmpty { line += "  " + text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    lines.append(line)
                    for key in object.keys.sorted() where object[key] is [Any] || object[key] is [String: Any] {
                        walk(object[key]!, depth: depth + 1)
                    }
                } else {
                    for key in object.keys.sorted() { walk(object[key]!, depth: depth + 1) }
                }
            }
        }
        walk(value, depth: 0)
        if lines.isEmpty, largestList > 0 { lines.append("\(largestList) kết quả") }
        return lines
    }

    /// The result of a Cursor `tool_call` "completed" event. Cursor does not document every shape, so this accepts
    /// `{"result": {"success": {…}}}` and friends and collects whatever text they carry.
    public static func cursor(_ call: [String: Any]) -> AgentToolResult? {
        guard let (key, raw) = call.first(where: { $0.value is [String: Any] }), let body = raw as? [String: Any] else { return nil }
        // A todo list is its arguments, not its (empty) result.
        if key.lowercased().contains("todo"), let todos = (body["args"] as? [String: Any])?["todos"] as? [[String: Any]] {
            let lines = todos.compactMap { item -> String? in
                guard let text = (item["content"] as? String) ?? (item["text"] as? String) else { return nil }
                let status = "\(item["status"] ?? "")".lowercased()
                return (status.contains("completed") ? "☑ " : (status.contains("progress") ? "▶ " : "☐ ")) + text
            }
            return AgentToolResult(failed: false, output: lines.joined(separator: "\n"))
        }
        guard let result = body["result"] else { return AgentToolResult(failed: false, output: "") }
        guard let object = result as? [String: Any] else { return AgentToolResult(failed: false, output: "\(result)") }
        let outcome = ["success", "failure", "error", "rejected", "denied", "timeout"].first { object[$0] != nil }
        let value: Any = outcome.map { object[$0]! } ?? object
        var failed = outcome.map { $0 != "success" } ?? ((object["is_error"] as? Bool) ?? false)
        var parts: [String] = []
        if let fields = value as? [String: Any] {
            let exit = (fields["exitCode"] as? NSNumber) ?? (fields["exit_code"] as? NSNumber)
            for name in ["stdout", "stderr", "interleavedOutput", "output", "content", "message", "errorMessage", "error", "reason", "text"] {
                if let text = fields[name] as? String, !text.isEmpty, !parts.contains(text) { parts.append(text) }
            }
            if let exit, exit.intValue != 0 {
                failed = true
                parts.append("exit \(exit.intValue)")
            }
            // A shape this does not know (search matches, listings): its file names and texts, never raw JSON.
            if parts.isEmpty, exit == nil, !fields.isEmpty { parts += readable(fields) }
        } else if let text = value as? String {
            parts.append(text)
        }
        if parts.isEmpty, failed { parts.append(outcome ?? "lỗi") }
        return AgentToolResult(failed: failed, output: parts.joined(separator: "\n"))
    }
}

/// The few lines of a result shown without expanding the step.
public struct AgentOutputPreview: Equatable {
    public var lines: [String]
    /// Something in these lines looks like an error (or the tool said it failed).
    public var problem: Bool
    /// Lines not shown.
    public var hidden: Int

    private static let errorWords = ["error", "exception", "traceback", "fatal", "panic", "failed", "failure", "not found",
                                     "no such file", "permission denied", "cannot ", "can't ", "unsupported", "segmentation fault",
                                     "npm err", "exit code", "lỗi", "không tìm thấy", "denied"]

    static func looksLikeError(_ line: String) -> Bool {
        let lower = line.lowercased()
        // "0 errors", "error: null" and the like are good news.
        if lower.contains("0 error") || lower.contains("no error") || lower.contains("0 failed") { return false }
        if lower.hasPrefix("exit "), lower != "exit 0" { return true }
        return errorWords.contains { lower.contains($0) }
    }

    /// `scanForErrors` is off for tools whose output is file text (a source file mentioning "error" is not one).
    /// `fromEnd` shows the last lines of a good result (commands) instead of the first.
    public static func make(output: String, failed: Bool, scanForErrors: Bool, fromEnd: Bool, count: Int = 3) -> AgentOutputPreview {
        var all = output.components(separatedBy: "\n")
        while let last = all.last, last.trimmingCharacters(in: .whitespaces).isEmpty { all.removeLast() }
        while let first = all.first, first.trimmingCharacters(in: .whitespaces).isEmpty { all.removeFirst() }
        guard !all.isEmpty else { return AgentOutputPreview(lines: [], problem: failed, hidden: 0) }
        let wanted = failed ? count + 1 : count
        let errorAt = (failed || scanForErrors) ? all.firstIndex(where: looksLikeError) : nil
        let start: Int
        if let errorAt {
            start = max(0, min(errorAt - 1, all.count - wanted))
        } else if failed || fromEnd {
            start = max(0, all.count - wanted)
        } else {
            start = 0
        }
        let shown = all[start..<min(all.count, start + wanted)].map { String($0.prefix(220)) }
        return AgentOutputPreview(lines: shown, problem: failed || errorAt != nil, hidden: all.count - shown.count)
    }
}
