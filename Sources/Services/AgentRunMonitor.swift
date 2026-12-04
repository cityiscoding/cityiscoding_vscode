import Combine
import Foundation

/// What the agent is doing right now, for the detail panel behind the status line: which model and server, the
/// request number, how much was sent and received, how long each step took, the tool being run.
@MainActor
public final class AgentRunMonitor: ObservableObject {
    public struct Event: Identifiable, Equatable {
        public enum Kind: Equatable { case request, reply, tool, command, warning, error, done }
        public let id = UUID()
        public let date: Date
        public let kind: Kind
        public let text: String
    }

    public struct Snapshot: Equatable {
        public var provider = ""
        public var model = ""
        public var format = ""
        public var server = ""
        public var taskStartedAt: Date?
        public var requestStartedAt: Date?
        public var firstDataAt: Date?
        public var lastDataAt: Date?
        public var finishedAt: Date?
        public var requests = 0
        public var round = 0
        public var hop = ""
        public var continuation = 0
        public var charsSent = 0
        public var charsReceived = 0
        public var totalCharsReceived = 0
        public var currentTool = ""
        public var currentToolStartedAt: Date?
        public var error = ""
    }

    @Published public private(set) var snapshot = Snapshot()
    @Published public private(set) var events: [Event] = []

    /// Counters that change with every chunk; published at most twice a second.
    private var pending = Snapshot()
    private var lastPublish = Date.distantPast

    private func publish(_ now: Bool = true) {
        guard now || Date().timeIntervalSince(lastPublish) > 0.5 else { return }
        lastPublish = Date()
        if snapshot != pending { snapshot = pending }
    }

    private func log(_ kind: Event.Kind, _ text: String) {
        events.append(Event(date: Date(), kind: kind, text: String(text.prefix(300))))
        if events.count > 200 { events.removeFirst(events.count - 200) }
    }

    /// A new message from the user.
    public func beginTask() {
        pending = Snapshot()
        pending.taskStartedAt = Date()
        events = []
        publish()
    }

    public func beginRequest(provider: String, model: String, format: String, baseURL: String, charsSent: Int,
                             round: Int, hop: Int, hops: Int, continuation: Int) {
        if pending.taskStartedAt == nil { pending.taskStartedAt = Date() }
        pending.provider = provider
        pending.model = model
        pending.format = format
        pending.server = URL(string: baseURL)?.host ?? baseURL
        pending.requestStartedAt = Date()
        pending.firstDataAt = nil
        pending.lastDataAt = nil
        pending.finishedAt = nil
        pending.requests += 1
        pending.round = round
        pending.hop = hops > 1 ? "\(hop)/\(hops)" : ""
        pending.continuation = continuation
        pending.charsSent = charsSent
        pending.charsReceived = 0
        pending.currentTool = ""
        pending.currentToolStartedAt = nil
        pending.error = ""
        log(.request, "Yêu cầu #\(pending.requests) → \(model.isEmpty ? provider : model)" + (continuation > 0 ? " (viết tiếp \(continuation))" : ""))
        publish()
    }

    public func received(_ chunk: String) {
        let now = Date()
        let first = pending.firstDataAt == nil
        if first {
            pending.firstDataAt = now
            let wait = now.timeIntervalSince(pending.requestStartedAt ?? now)
            log(.reply, "Bắt đầu trả lời sau \(Self.seconds(wait))")
        }
        pending.lastDataAt = now
        pending.charsReceived += chunk.count
        pending.totalCharsReceived += chunk.count
        publish(first)
    }

    public func toolStarted(_ name: String, command: Bool = false) {
        pending.currentTool = String(name.prefix(200))
        pending.currentToolStartedAt = Date()
        pending.lastDataAt = Date()
        log(command ? .command : .tool, name)
        publish()
    }

    public func toolFinished(ok: Bool, note: String = "") {
        if let started = pending.currentToolStartedAt {
            let name = pending.currentTool
            log(ok ? .tool : .warning, "\(ok ? "✓" : "✗") \(name.prefix(80)) · \(Self.seconds(Date().timeIntervalSince(started)))" + (note.isEmpty ? "" : " · " + note))
        }
        pending.currentTool = ""
        pending.currentToolStartedAt = nil
        publish()
    }

    public func warning(_ text: String) {
        log(.warning, text)
        publish()
    }

    public func requestFinished(error: String?) {
        let now = Date()
        pending.finishedAt = now
        pending.currentTool = ""
        pending.currentToolStartedAt = nil
        if let error {
            pending.error = String(error.prefix(500))
            log(.error, error)
        } else {
            log(.done, "Xong yêu cầu #\(pending.requests): \(pending.charsReceived) ký tự")
        }
        // One line per request in Debug.txt: who answered, how much, how fast (never the prompt or the answer).
        let started = pending.requestStartedAt ?? now
        let firstData = pending.firstDataAt.map { Self.seconds($0.timeIntervalSince(started)) } ?? "none"
        let summary = "request #\(pending.requests) provider=\(pending.provider) format=\(pending.format) model=\(pending.model) host=\(pending.server)"
            + " round=\(pending.round)\(pending.continuation > 0 ? " continuation=\(pending.continuation)" : ""): sent \(pending.charsSent) chars,"
            + " received \(pending.charsReceived) chars, first data after \(firstData), took \(Self.seconds(now.timeIntervalSince(started)))"
        if let error {
            AppDiagnosticLog.shared.record("agent", summary + "; failed: " + String(error.prefix(400)), level: "warning")
        } else {
            AppDiagnosticLog.shared.record("agent", summary)
        }
        publish()
    }

    public nonisolated static func seconds(_ value: TimeInterval) -> String {
        value < 60 ? String(format: "%.1fs", max(0, value)) : "\(Int(value) / 60)m\(Int(value) % 60)s"
    }
}
