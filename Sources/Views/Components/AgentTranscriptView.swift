import SwiftUI
import UIKit

/// The agent's reply drawn the way Claude Code and Cursor show it: prose, code boxes with a copy button, and one
/// compact row per tool step (verb + target + state), with long runs of steps folded.
struct AgentTranscriptView: View {
    struct Step: Identifiable, Equatable {
        let id: Int
        let name: String
        let detail: String
        var writes: Bool
    }

    enum Block: Equatable {
        case text(String)
        case code(language: String, body: String)
        case steps([Step])
    }

    let text: String
    let isStreaming: Bool
    let palette: IDEColorPalette
    let markdown: (String) -> AttributedString

    var body: some View {
        let blocks = Self.parse(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                let last = index == blocks.count - 1
                switch block {
                case .text(let value):
                    Text(markdown(Self.prettify(value) + (isStreaming && last ? " ▍" : "")))
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(hex: palette.foreground))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let language, let code):
                    AgentCodeBox(language: language, code: code, palette: palette)
                case .steps(let steps):
                    AgentStepGroup(steps: steps, running: isStreaming && last, palette: palette)
                }
            }
        }
    }

    // MARK: - Parsing

    /// Tool lines are what the CLI agents emit: 🔧 `name detail` / ✏️ `name detail`.
    static func step(from line: String, id: Int) -> Step? {
        let writes = line.hasPrefix("✏️")
        guard writes || line.hasPrefix("🔧"), let open = line.firstIndex(of: "`"), let close = line.lastIndex(of: "`"), open < close else { return nil }
        let inner = line[line.index(after: open)..<close]
        let parts = inner.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let name = parts.first else { return nil }
        return Step(id: id, name: String(name), detail: parts.count > 1 ? String(parts[1]) : "", writes: writes)
    }

    static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var prose: [Substring] = []
        var steps: [Step] = []
        var code: [Substring]?
        var language = ""
        var stepID = 0

        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { blocks.append(.text(joined)) }
            prose = []
        }
        func flushSteps() {
            if !steps.isEmpty { blocks.append(.steps(steps)) }
            steps = []
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if trimmed.hasPrefix("```") {
                    blocks.append(.code(language: language, body: code!.joined(separator: "\n")))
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
            if let parsed = step(from: trimmed, id: stepID) {
                stepID += 1
                flushProse()
                steps.append(parsed)
                continue
            }
            if trimmed.isEmpty && !steps.isEmpty { continue }
            flushSteps()
            prose.append(line)
        }
        flushSteps()
        flushProse()
        // A fence still open while streaming.
        if let code { blocks.append(.code(language: language, body: code.joined(separator: "\n"))) }
        return blocks
    }

    /// Headings and bullets, which the inline-only markdown renderer leaves as typed.
    static func prettify(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let indent = line.prefix { $0 == " " }
            let rest = line.dropFirst(indent.count)
            if rest.hasPrefix("- ") || rest.hasPrefix("* ") { return indent + "• " + rest.dropFirst(2) }
            if rest.hasPrefix("#") {
                let title = rest.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if !title.isEmpty { return "**" + title.replacingOccurrences(of: "**", with: "") + "**" }
            }
            return String(line)
        }.joined(separator: "\n")
    }

    /// Claude Code's verbs for tool names of the different agents.
    static func verb(_ name: String) -> (title: String, icon: String) {
        let n = name.lowercased()
        if n.contains("shell") || n.contains("bash") || n.contains("terminal") || n.contains("command") || n == "$" { return ("Bash", "terminal") }
        if n.contains("browse") || n.contains("web") || n.contains("fetch") { return ("Web", "globe") }
        if n.contains("delete") { return ("Delete", "trash") }
        if n.contains("write") || n.contains("edit") || n.contains("patch") || n.contains("replace") { return ("Update", "pencil") }
        if n.contains("grep") || n.contains("search") || n.contains("find") || n.contains("glob") { return ("Search", "magnifyingglass") }
        if n.contains("list") || n == "ls" { return ("List", "folder") }
        if n.contains("read") { return ("Read", "doc.text") }
        return (name, "wrench.and.screwdriver")
    }
}

/// One tool step: state dot, verb, target.
struct AgentStepRow: View {
    enum State { case running, done, failed }

    let name: String
    let detail: String
    let state: State
    let palette: IDEColorPalette

    @SwiftUI.State private var expanded = false
    @SwiftUI.State private var pulse = false

    var body: some View {
        let verb = AgentTranscriptView.verb(name)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(state == .failed ? Color.orange : (state == .running ? Color(hex: palette.accent) : Color.green))
                .frame(width: 6, height: 6)
                .opacity(state == .running && pulse ? 0.25 : 1)
                .animation(state == .running ? Animation.easeInOut(duration: 0.6).repeatForever(autoreverses: true) : Animation.default, value: pulse)
            Image(systemName: verb.icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .frame(width: 13)
            Text(verb.title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Color(hex: palette.foreground))
            Text(detail)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .lineLimit(expanded ? nil : 1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
        .contextMenu {
            Button { UIPasteboard.general.string = detail } label: { Label("Sao chép", systemImage: "doc.on.doc") }
        }
        .onAppear { if state == .running { pulse = true } }
    }
}

private struct AgentStepGroup: View {
    let steps: [AgentTranscriptView.Step]
    /// The last step of the group is still in progress.
    let running: Bool
    let palette: IDEColorPalette
    @State private var showAll = false

    private static let visibleTail = 4

    var body: some View {
        let hidden = showAll ? 0 : max(0, steps.count - Self.visibleTail - 1)
        VStack(alignment: .leading, spacing: 1) {
            if steps.count > Self.visibleTail + 1 {
                Button {
                    showAll.toggle()
                } label: {
                    Label(showAll ? "Thu gọn các bước" : "\(hidden) bước trước", systemImage: showAll ? "chevron.up" : "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(hex: palette.accent))
                }
                .buttonStyle(.plain)
                .padding(.vertical, 2)
            }
            ForEach(steps.dropFirst(hidden)) { step in
                AgentStepRow(name: step.name, detail: step.detail,
                             state: running && step.id == steps.last?.id ? .running : .done, palette: palette)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(hex: palette.currentLineBackground).opacity(0.55))
        .cornerRadius(8)
    }
}

private struct AgentCodeBox: View {
    let language: String
    let code: String
    let palette: IDEColorPalette
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Đã chép" : "Sao chép", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(copied ? .green : Color(hex: palette.accent))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            Divider().overlay(Color.white.opacity(0.08))
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code.isEmpty ? " " : code)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(hex: palette.foreground))
                    .textSelection(.enabled)
                    .padding(8)
            }
        }
        .background(Color.black.opacity(0.28))
        .cornerRadius(8)
    }
}

/// The line under the chat while the agent works: animated mark, current phase, elapsed time and characters
/// received. Tapping it opens the run details.
struct AgentStatusLine: View {
    let status: String
    @ObservedObject var monitor: AgentRunMonitor
    let palette: IDEColorPalette
    let tint: Color
    let onTap: () -> Void

    private static let frames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    var body: some View {
        Button(action: onTap) {
            TimelineView(.periodic(from: .now, by: 0.12)) { timeline in
                let tick = Int(timeline.date.timeIntervalSinceReferenceDate / 0.12)
                HStack(spacing: 7) {
                    Text(Self.frames[tick % Self.frames.count])
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(tint)
                        .frame(width: 15)
                    Text(status)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: palette.foreground))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    Text(meter(at: timeline.date))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(hex: palette.currentLineBackground).opacity(0.6))
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Xem chi tiết yêu cầu")
    }

    private func meter(at date: Date) -> String {
        guard let start = monitor.snapshot.taskStartedAt else { return "" }
        let elapsed = Int(max(0, date.timeIntervalSince(start)))
        let time = elapsed < 60 ? "\(elapsed)s" : "\(elapsed / 60)m\(elapsed % 60)s"
        let received = monitor.snapshot.totalCharsReceived
        return received > 0 ? "\(time) · ↓\(received >= 1000 ? String(format: "%.1fk", Double(received) / 1000) : "\(received)")" : time
    }
}

/// Everything known about the running (or last) request.
struct AgentRunDetailSheet: View {
    @ObservedObject var monitor: AgentRunMonitor
    let status: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationContainer {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                List {
                    let s = monitor.snapshot
                    Section("Trạng thái") {
                        row("Đang làm", status.isEmpty ? (s.finishedAt == nil && s.requestStartedAt != nil ? "Đang chờ" : "Rảnh") : status)
                        if !s.currentTool.isEmpty {
                            row("Công cụ", s.currentTool + since(s.currentToolStartedAt, timeline.date))
                        }
                        if !s.error.isEmpty { row("Lỗi", s.error) }
                    }
                    Section("Model") {
                        row("Model", s.model.isEmpty ? "—" : s.model)
                        row("Nhà cung cấp", s.provider.isEmpty ? "—" : s.provider)
                        row("Giao thức", s.format.isEmpty ? "—" : s.format)
                        row("Máy chủ", s.server.isEmpty ? "—" : s.server)
                        if !s.hop.isEmpty { row("Dự phòng", "đang dùng lựa chọn \(s.hop)") }
                    }
                    Section("Yêu cầu") {
                        row("Số yêu cầu / vòng", "\(s.requests) / \(s.round + 1)")
                        if s.continuation > 0 { row("Viết tiếp", "\(s.continuation) lần") }
                        row("Đã gửi", "\(s.charsSent) ký tự (≈\(s.charsSent / 4) token)")
                        row("Đã nhận", "\(s.charsReceived) ký tự lần này · \(s.totalCharsReceived) tổng")
                        if let start = s.requestStartedAt {
                            let end = s.finishedAt ?? timeline.date
                            row("Thời gian yêu cầu", AgentRunMonitor.seconds(end.timeIntervalSince(start)))
                            row("Chờ chữ đầu tiên", AgentRunMonitor.seconds((s.firstDataAt ?? end).timeIntervalSince(start)))
                        }
                        if s.finishedAt == nil, let last = s.lastDataAt {
                            row("Dữ liệu gần nhất", AgentRunMonitor.seconds(timeline.date.timeIntervalSince(last)) + " trước")
                        }
                        if let task = s.taskStartedAt { row("Từ lúc bạn gửi", AgentRunMonitor.seconds(timeline.date.timeIntervalSince(task))) }
                    }
                    Section("Nhật ký (\(monitor.events.count))") {
                        ForEach(monitor.events.reversed()) { event in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: icon(event.kind))
                                    .font(.system(size: 10))
                                    .foregroundColor(color(event.kind))
                                    .frame(width: 14)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(event.text).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                                    Text(event.date, style: .time).font(.system(size: 9.5)).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chi tiết yêu cầu")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.system(size: 12.5))
    }

    private func since(_ date: Date?, _ now: Date) -> String {
        date.map { " (" + AgentRunMonitor.seconds(now.timeIntervalSince($0)) + ")" } ?? ""
    }

    private func icon(_ kind: AgentRunMonitor.Event.Kind) -> String {
        switch kind {
        case .request: return "arrow.up.circle"
        case .reply: return "arrow.down.circle"
        case .tool: return "wrench.and.screwdriver"
        case .command: return "terminal"
        case .warning: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        case .done: return "checkmark.circle"
        }
    }

    private func color(_ kind: AgentRunMonitor.Event.Kind) -> Color {
        switch kind {
        case .warning: return .orange
        case .error: return .red
        case .done: return .green
        default: return .accentColor
        }
    }
}
