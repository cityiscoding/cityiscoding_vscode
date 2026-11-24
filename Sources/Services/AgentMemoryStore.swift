import Foundation

/// Context that survives switching models and sessions, shared by every agent (API models, Claude Code, Copilot CLI):
///
/// - **Session work log**: what was actually done in this chat (files edited / reverted, commands and exit codes,
///   which model did it), rebuilt from the messages, so a model picked mid-session knows the state of the work.
/// - **Older turns**: the history window sends the last turns verbatim; everything before is condensed here (or the
///   `/compact` summary written by a model replaces it).
/// - **Project memory** `.cityiscoding/agent-memory.md`: durable notes for this project (`/remember`, `/init`),
///   plus the project's own `AGENTS.md` / `CLAUDE.md` instructions, sent to every model.
/// - **`@chat:<name>`**: pulls another session's summary, log and last requests into the current one.
enum AgentMemoryStore {
    static func memoryURL(root: URL) -> URL {
        root.appendingPathComponent(".cityiscoding/agent-memory.md")
    }

    static func readProjectMemory(root: URL, maxChars: Int = 3500) -> String {
        guard let text = try? String(contentsOf: memoryURL(root: root), encoding: .utf8) else { return "" }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > maxChars ? "…" + String(trimmed.suffix(maxChars)) : trimmed
    }

    /// The project's own agent instructions (first found, clipped).
    static func readProjectInstructions(root: URL, maxChars: Int = 3000) -> String {
        for name in ["AGENTS.md", "CLAUDE.md", ".github/copilot-instructions.md", ".cursorrules"] {
            if let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                return "(\(name))\n" + (trimmed.count > maxChars ? String(trimmed.prefix(maxChars)) + "\n…" : trimmed)
            }
        }
        return ""
    }

    @discardableResult
    static func remember(_ note: String, root: URL, model: String) -> Bool {
        let clean = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let url = memoryURL(root: root)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let line = "- \(clean)  _(\(formatter.string(from: Date()))\(model.isEmpty ? "" : ", " + model))_\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            return true
        }
        let header = "# Agent memory (Cityiscoding)\n\nGhi chú lâu dài cho dự án này; mọi model agent đều đọc file này.\n\n"
        return (try? (header + line).write(to: url, atomically: true, encoding: .utf8)) != nil
    }

    // MARK: - Session work log

    /// One line per thing done in the chat (newest last), e.g. `✔ edit src/app.ts (+12/-3) [gpt-5]`.
    static func workLog(_ messages: [AIChatMessage], maxLines: Int = 40) -> String {
        var lines: [String] = []
        for message in messages where message.role == .assistant {
            let model = message.modelLabel.map { " [\($0)]" } ?? ""
            for edit in message.proposedEdits {
                let mark: String
                switch edit.state {
                case .applied: mark = "✔ edited"
                case .rejected: mark = "✘ rejected edit"
                case .pending: mark = "… proposed edit (not applied yet)"
                }
                lines.append("\(mark) \(edit.relativePath) (+\(edit.addedCount)/-\(edit.removedCount))\(model)")
            }
            for command in message.proposedCommands {
                switch command.state {
                case .done:
                    lines.append("$ \(command.command.prefix(120)) → exit \(command.exitCode ?? -1)\(command.timedOut ? " (timeout)" : "")\(model)")
                case .rejected:
                    lines.append("skipped: $ \(command.command.prefix(120))")
                default:
                    break
                }
            }
        }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    /// Condensed older turns (those outside the verbatim history window).
    static func olderTurnsDigest(_ messages: [AIChatMessage], keepRecent: Int, maxChars: Int = 2500) -> String {
        let real = messages.filter { $0.role != .system && !$0.isStreaming }
        guard real.count > keepRecent else { return "" }
        var lines: [String] = []
        for message in real.dropLast(keepRecent) {
            let text = message.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if message.role == .user {
                lines.append("User: " + String(text.prefix(220)))
            } else {
                let clean = text.replacingOccurrences(of: #"<file_edit[\s\S]*?</file_edit>"#, with: "[file edit]", options: .regularExpression)
                lines.append("Assistant\(message.modelLabel.map { " (\($0))" } ?? ""): " + String(clean.prefix(160)))
            }
        }
        var text = lines.joined(separator: "\n")
        if text.count > maxChars { text = "…" + String(text.suffix(maxChars)) }
        return text
    }

    /// What Claude Code did in its own conversation (for an API model taking over, and the reverse).
    static func claudeDigest(_ messages: [ClaudeCodeMessage], maxLines: Int = 30) -> String {
        messages.suffix(80).compactMap { message -> String? in
            let text = message.text.replacingOccurrences(of: "\n", with: " ")
            switch message.role {
            case .user: return "User: " + String(text.prefix(200))
            case .assistant: return "Claude Code: " + String(text.prefix(200))
            case .tool: return String(text.prefix(160))
            case .error: return "error: " + String(text.prefix(160))
            case .system: return nil
            }
        }.suffix(maxLines).joined(separator: "\n")
    }

    // MARK: - @chat:<session>

    static func slug(_ title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).lowercased()
            .replacingOccurrences(of: "đ", with: "d")
        let mapped = folded.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let collapsed = String(mapped).components(separatedBy: "-").filter { !$0.isEmpty }.joined(separator: "-")
        return String(collapsed.prefix(32))
    }

    /// `@chat:<slug>` tokens in a prompt → sessions.
    static func mentionedSessions(in prompt: String, sessions: [AIChatSession], excluding current: UUID?) -> [AIChatSession] {
        guard prompt.contains("@chat:"), let regex = try? NSRegularExpression(pattern: #"@chat:([A-Za-z0-9\-]+)"#) else { return [] }
        let ns = prompt as NSString
        var result: [AIChatSession] = []
        for match in regex.matches(in: prompt, range: NSRange(location: 0, length: ns.length)) {
            let wanted = ns.substring(with: match.range(at: 1)).lowercased()
            if let session = sessions.first(where: { $0.id != current && slug($0.title) == wanted })
                ?? sessions.first(where: { $0.id != current && slug($0.title).hasPrefix(wanted) }),
               !result.contains(where: { $0.id == session.id }) {
                result.append(session)
            }
        }
        return result
    }

    static func sessionDigest(_ session: AIChatSession, maxChars: Int = 3500) -> String {
        var parts: [String] = ["Session \"\(session.title)\" (\(session.updatedAt.formatted(date: .abbreviated, time: .shortened)))"]
        if let summary = session.summary, !summary.isEmpty { parts.append("Summary:\n" + summary) }
        let log = workLog(session.messages, maxLines: 25)
        if !log.isEmpty { parts.append("Work done:\n" + log) }
        let recent = olderTurnsDigest(session.messages, keepRecent: 0, maxChars: 1800)
        if !recent.isEmpty { parts.append("Conversation:\n" + recent) }
        let text = parts.joined(separator: "\n")
        return text.count > maxChars ? String(text.prefix(maxChars)) + "\n…" : text
    }
}
