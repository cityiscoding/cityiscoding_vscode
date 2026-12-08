import Foundation

/// Reads `claude -p --output-format stream-json --verbose [--include-partial-messages]` line by line for the generic
/// agent path (provider format `.claudeCode`), so the answer appears token by token instead of all at once at the end
/// (the old `--output-format text` path showed nothing until the CLI exited: first data after 1m36s, 2026-12-07).
/// Foundation only: Tools/tests-rs compiles it with swiftc and feeds it recorded lines.
struct ClaudeStreamReader {
    enum Event: Equatable {
        case text(String)
        case model(String)
        case error(String)
    }

    /// Some answer text was produced (partial or whole).
    private(set) var sawText = false
    /// A JSON event of any kind arrived (the CLI speaks stream-json).
    private(set) var sawEvent = false
    /// The `result` event's error flag, once it arrived.
    private(set) var finishedWithError: Bool?
    /// Partial deltas arrived for the message in progress: its whole copy (`assistant`) must not be shown again.
    private var streamedCurrentMessage = false
    private var endsWithNewline = true

    /// The events of one line; nil when the line is not a stream-json object (plain CLI output or an error text).
    mutating func read(_ line: String) -> [Event]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        sawEvent = true
        switch type {
        case "system":
            if (object["subtype"] as? String) == "init", let model = object["model"] as? String, !model.isEmpty {
                return [.model(model)]
            }
        case "stream_event":
            guard let event = object["event"] as? [String: Any] else { return [] }
            switch event["type"] as? String {
            case "message_start":
                streamedCurrentMessage = false
            case "content_block_start":
                // A second text block (after a tool call) starts on a new paragraph.
                if ((event["content_block"] as? [String: Any])?["type"] as? String) == "text", sawText, !endsWithNewline {
                    return [emit("\n\n")]
                }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], (delta["type"] as? String) == "text_delta",
                   let text = delta["text"] as? String, !text.isEmpty {
                    streamedCurrentMessage = true
                    return [emit(text)]
                }
            default:
                break
            }
        case "assistant":
            // The finished message: shown only when the CLI did not stream it (older CLI without partial messages).
            defer { streamedCurrentMessage = false }
            guard !streamedCurrentMessage,
                  let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return [] }
            let text = blocks.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
            guard !text.isEmpty else { return [] }
            return [emit((sawText && !endsWithNewline ? "\n\n" : "") + text)]
        case "result":
            let failed = (object["is_error"] as? Bool) == true
            finishedWithError = failed
            let result = (object["result"] as? String) ?? ""
            if failed { return [.error(result.isEmpty ? ((object["subtype"] as? String) ?? "error") : result)] }
            if !sawText, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [emit(result)] }
        default:
            break
        }
        return []
    }

    private mutating func emit(_ text: String) -> Event {
        sawText = true
        endsWithNewline = text.hasSuffix("\n")
        return .text(text)
    }
}
