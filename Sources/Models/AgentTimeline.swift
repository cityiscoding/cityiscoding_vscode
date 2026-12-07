import Foundation

/// The one shape every agent's reply is drawn from (API models, Cursor, Copilot, Claude Code): prose, code, tool
/// steps with their results, thinking and notes, in the order they happened.
public struct AgentActivity: Equatable, Identifiable, Codable {
    public enum State: String, Equatable, Codable { case running, done, failed }

    public struct Todo: Equatable, Codable {
        public var text: String
        /// "pending", "in_progress" or "completed".
        public var status: String
    }

    public var id: String
    public var name: String
    public var detail: String
    public var state: State
    public var output: String
    /// What an edit replaced and wrote, for the inline preview.
    public var removed: String
    public var added: String
    public var todos: [Todo]

    public init(id: String, name: String, detail: String, state: State = .done, output: String = "",
                removed: String = "", added: String = "", todos: [Todo] = []) {
        self.id = id
        self.name = name
        self.detail = detail
        self.state = state
        self.output = output
        self.removed = removed
        self.added = added
        self.todos = todos
    }

    /// The result in one short line under the step ("⎿ 124 dòng"). Empty when `preview` shows the lines themselves.
    public var summary: String {
        if !added.isEmpty || !removed.isEmpty {
            return "+\(Self.lineCount(added)) −\(Self.lineCount(removed)) dòng"
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return state == .running ? "đang chạy…" : (state == .failed ? "lỗi" : "") }
        if preview != nil { return "" }
        let count = trimmed.components(separatedBy: "\n").count
        return count == 1 ? String(trimmed.prefix(120)) : "\(count) dòng"
    }

    /// A few lines of the result, to see at a glance whether the step went well. A file that was read is not
    /// previewed (its line count is enough) unless the read failed.
    public var preview: AgentOutputPreview? {
        guard todos.isEmpty, !output.isEmpty else { return nil }
        let kind = category
        // A task list's words ("fix error handling") are not errors, and more of it is worth seeing.
        let isPlan = name.lowercased().contains("todo")
        if state != .failed, !isPlan, kind == .read || kind == .edit { return nil }
        let preview = AgentOutputPreview.make(output: output, failed: state == .failed,
                                              scanForErrors: !isPlan && (kind == .command || kind == .web || kind == .other),
                                              fromEnd: kind == .command, count: isPlan ? 8 : 3)
        return preview.lines.isEmpty ? nil : preview
    }

    /// Failed, or its output shows an error.
    public var hasProblem: Bool { state == .failed || (preview?.problem ?? false) }

    static func lineCount(_ text: String) -> Int {
        text.isEmpty ? 0 : text.trimmingCharacters(in: .newlines).components(separatedBy: "\n").count
    }

    public enum Category: Int, CaseIterable { case read, search, edit, command, web, other }

    public var category: Category {
        let n = name.lowercased()
        if n.contains("shell") || n.contains("bash") || n.contains("terminal") || n.contains("command") || n == "$" { return .command }
        if n.contains("browse") || n.contains("web") || n.contains("fetch") { return .web }
        if n.contains("write") || n.contains("edit") || n.contains("patch") || n.contains("replace") || n.contains("delete") { return .edit }
        if n.contains("grep") || n.contains("search") || n.contains("find") || n.contains("glob") || n.contains("list") || n == "ls" { return .search }
        if n.contains("read") { return .read }
        return .other
    }

    /// "Đọc 4 · tìm 2 · chạy 3 lệnh", the folded header of a long run of steps.
    public static func overview(_ steps: [AgentActivity]) -> String {
        var counts: [Category: Int] = [:]
        for step in steps { counts[step.category, default: 0] += 1 }
        let parts = Category.allCases.compactMap { category -> String? in
            guard let n = counts[category] else { return nil }
            switch category {
            case .read: return "đọc \(n) file"
            case .search: return "tìm \(n) lần"
            case .edit: return "sửa \(n) lần"
            case .command: return "chạy \(n) lệnh"
            case .web: return "mở \(n) trang"
            case .other: return "\(n) bước khác"
            }
        }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

public enum AgentTimelineItem: Equatable {
    case text(String)
    case code(language: String, body: String)
    case steps([AgentActivity])
    case thinking(String)
    case note(String)
    /// An error reported by the agent itself.
    case problem(String)
}

public enum AgentTimeline {
    /// Puts the state and output of the app's own tools (`activities`, by line id) on their lines.
    public static func overlay(_ items: [AgentTimelineItem], _ activities: [String: AgentActivity]) -> [AgentTimelineItem] {
        guard !activities.isEmpty else { return items }
        return items.map { item in
            guard case .steps(let steps) = item else { return item }
            return .steps(steps.map { step in
                guard let known = activities[step.id] else { return step }
                var merged = step
                merged.state = known.state
                merged.output = known.output
                return merged
            })
        }
    }

    /// Tool lines are what the CLI agents emit: 🔧 `name detail` / ✏️ `name detail`.
    static func step(from line: String, id: Int) -> AgentActivity? {
        guard line.hasPrefix("✏️") || line.hasPrefix("🔧"), let open = line.firstIndex(of: "`"),
              let close = line.lastIndex(of: "`"), open < close else { return nil }
        let inner = line[line.index(after: open)..<close]
        let parts = inner.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let name = parts.first else { return nil }
        return AgentActivity(id: toolID(in: line[line.index(after: close)...]) ?? "line-\(id)", name: String(name),
                             detail: parts.count > 1 ? String(parts[1]) : "")
    }

    /// The tag that ties a tool line to its result: ` ⟨t:ID⟩` after the closing backtick.
    public static func toolTag(_ id: String) -> String {
        let clean = String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(64))
        return clean.isEmpty ? "" : " ⟨t:\(clean)⟩"
    }

    static func toolID(in suffix: Substring) -> String? {
        guard let start = suffix.range(of: "⟨t:"), let end = suffix.range(of: "⟩", range: start.upperBound..<suffix.endIndex) else { return nil }
        return String(suffix[start.upperBound..<end.lowerBound])
    }

    /// The reply without the tags, for the history sent to a model and for copying.
    public static func stripToolTags(_ text: String) -> String {
        guard text.contains("⟨t:") else { return text }
        return text.replacingOccurrences(of: #" ?⟨t:[A-Za-z0-9_\-]*⟩"#, with: "", options: .regularExpression)
    }

    /// A reply's markdown-ish text. `results` are the outputs of its tagged tool lines. While streaming, a tagged step
    /// without a result is still running; so is an untagged one that ends the text.
    public static func parse(_ text: String, isStreaming: Bool, results: [String: AgentToolResult] = [:]) -> [AgentTimelineItem] {
        var items: [AgentTimelineItem] = []
        var prose: [Substring] = []
        var steps: [AgentActivity] = []
        var code: [Substring]?
        var language = ""
        var stepID = 0

        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { items.append(.text(joined)) }
            prose = []
        }
        func flushSteps() {
            if !steps.isEmpty { items.append(.steps(steps)) }
            steps = []
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if trimmed.hasPrefix("```") {
                    items.append(.code(language: language, body: code!.joined(separator: "\n")))
                    code = nil
                } else {
                    code!.append(line)
                }
                continue
            }
            if trimmed.hasPrefix("```") {
                flushSteps()
                flushProse()
                language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                code = []
                continue
            }
            if var parsed = step(from: trimmed, id: stepID) {
                stepID += 1
                flushProse()
                if let result = results[parsed.id] {
                    parsed.state = result.failed ? .failed : .done
                    parsed.output = result.output
                } else if isStreaming, !results.isEmpty, !parsed.id.hasPrefix("line-") {
                    parsed.state = .running
                }
                steps.append(parsed)
                continue
            }
            // The app's own remarks, such as a model failover.
            if trimmed.hasPrefix("_("), trimmed.hasSuffix(")_"), trimmed.count > 4 {
                flushSteps()
                flushProse()
                items.append(.note(String(trimmed.dropFirst(2).dropLast(2))))
                continue
            }
            if trimmed.isEmpty && !steps.isEmpty { continue }
            flushSteps()
            prose.append(line)
        }
        if isStreaming, code == nil, prose.isEmpty, let last = steps.last, results[last.id] == nil {
            steps[steps.count - 1].state = .running
        }
        flushSteps()
        flushProse()
        // A fence still open while streaming.
        if let code { items.append(.code(language: language, body: code.joined(separator: "\n"))) }
        return items
    }

    /// Headings, bullets and check boxes, which the inline-only markdown renderer leaves as typed.
    public static func prettify(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let indent = line.prefix { $0 == " " }
            let rest = line.dropFirst(indent.count)
            if rest.hasPrefix("- [ ] ") { return indent + "☐ " + rest.dropFirst(6) }
            if rest.hasPrefix("- [x] ") || rest.hasPrefix("- [X] ") { return indent + "☑ " + rest.dropFirst(6) }
            if rest.hasPrefix("- ") || rest.hasPrefix("* ") { return indent + "• " + rest.dropFirst(2) }
            if rest.hasPrefix("#") {
                let title = rest.drop { $0 == "#" }
                if title.hasPrefix(" ") {
                    return "**" + title.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "") + "**"
                }
            }
            return String(line)
        }.joined(separator: "\n")
    }
}

// MARK: - Claude Code

/// One line of the Claude Code conversation shown in the app.
public struct ClaudeCodeMessage: Identifiable, Equatable, Codable {
    public enum Role: String, Equatable, Codable { case user, assistant, tool, system, error }
    public var id = UUID()
    public var role: Role
    public var text: String
    /// The tool step of a `.tool` line: its input, then its result.
    public var activity: AgentActivity?
    /// A `.system` line holding the model's thinking.
    public var isThinking = false

    public init(role: Role, text: String, activity: AgentActivity? = nil, isThinking: Bool = false) {
        self.role = role
        self.text = text
        self.activity = activity
        self.isThinking = isThinking
    }
}

/// What the user sent, or everything the agent did in answer to it. Keeps the id of its first line, so the chat's
/// scroll position stays put while the turn grows.
public struct AgentTurn: Equatable, Identifiable {
    public let id: UUID
    public var userText: String?
    public var items: [AgentTimelineItem]
}

public extension AgentTimeline {
    /// A reply's items in rows of about `size` lines; a run of tool steps longer than that is split too.
    static func chunks(_ items: [AgentTimelineItem], size: Int) -> [[AgentTimelineItem]] {
        var flat: [AgentTimelineItem] = []
        for item in items {
            if case .steps(let steps) = item, steps.count > size {
                for start in stride(from: 0, to: steps.count, by: size) {
                    flat.append(.steps(Array(steps[start..<min(start + size, steps.count)])))
                }
            } else {
                flat.append(item)
            }
        }
        guard !flat.isEmpty else { return [[]] }
        var result: [[AgentTimelineItem]] = []
        var current: [AgentTimelineItem] = []
        var weight = 0
        for item in flat {
            let cost: Int
            if case .steps(let steps) = item { cost = steps.count } else { cost = 1 }
            if !current.isEmpty, weight + cost > size {
                result.append(current)
                current = []
                weight = 0
            }
            current.append(item)
            weight += cost
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func turns(from messages: [ClaudeCodeMessage], isRunning: Bool) -> [AgentTurn] {
        var turns: [AgentTurn] = []
        var open: AgentTurn?
        func close() {
            if let turn = open, !turn.items.isEmpty { turns.append(turn) }
            open = nil
        }
        func add(_ new: [AgentTimelineItem], id: UUID) {
            if open == nil { open = AgentTurn(id: id, userText: nil, items: []) }
            for item in new {
                // Neighbouring tool lines make one group.
                if case .steps(let more) = item, case .steps(let previous)? = open!.items.last {
                    open!.items[open!.items.count - 1] = .steps(previous + more)
                } else {
                    open!.items.append(item)
                }
            }
        }
        for message in messages {
            switch message.role {
            case .user:
                close()
                turns.append(AgentTurn(id: message.id, userText: message.text, items: []))
            case .assistant:
                add(parse(message.text, isStreaming: false), id: message.id)
            case .tool:
                var activity = message.activity
                    ?? step(from: message.text, id: 0)
                    ?? AgentActivity(id: message.id.uuidString, name: message.text.replacingOccurrences(of: "🔧 ", with: ""), detail: "")
                if !isRunning, activity.state == .running { activity.state = .done }
                add([.steps([activity])], id: message.id)
            case .system:
                add([message.isThinking ? .thinking(message.text) : .note(message.text)], id: message.id)
            case .error:
                add([.problem(message.text)], id: message.id)
            }
        }
        close()
        return turns
    }
}
