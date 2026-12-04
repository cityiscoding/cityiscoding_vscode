import SwiftUI
import UIKit

/// A reply drawn the way Claude Code and Cursor show their work, the same for every agent: prose, code boxes, one
/// row per tool step with its state and result (edits with a diff preview), plans as check lists, folded thinking.
struct AgentTimelineView: View {
    let items: [AgentTimelineItem]
    let isStreaming: Bool
    let palette: IDEColorPalette
    let tint: Color
    let markdown: (String) -> AttributedString

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                row(item, last: index == items.count - 1)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.22), value: items.count)
    }

    @ViewBuilder
    private func row(_ item: AgentTimelineItem, last: Bool) -> some View {
        switch item {
        case .text(let value):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                AgentDot(color: tint, pulsing: isStreaming && last)
                Text(markdown(AgentTimeline.prettify(value) + (isStreaming && last ? " ▍" : "")))
                    .font(.system(size: 12.5))
                    .lineSpacing(2)
                    .foregroundColor(Color(hex: palette.foreground))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .code(let language, let code):
            AgentCodeBox(language: language, code: code, palette: palette)
        case .steps(let steps):
            AgentStepGroup(steps: steps, palette: palette)
        case .thinking(let text):
            AgentThinkingRow(text: text, palette: palette)
        case .note(let text):
            Text(text)
                .font(.system(size: 10.5))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .problem(let message):
            AgentStopCard(info: AgentStopInfo.from(message: message, status: nil, urlError: nil, domain: "ClaudeCode",
                                                   code: 0, provider: "Claude Code", model: ""),
                          palette: palette)
        }
    }
}

/// The state dot of a line; it breathes while the work behind it runs.
struct AgentDot: View {
    let color: Color
    var pulsing = false
    @State private var dim = false

    var body: some View {
        Group {
            if pulsing {
                // A render-server animation: the view's body is not re-run for every frame (a 10 Hz TimelineView per
                // running line competed with the streamed text for the main thread).
                Circle().fill(color)
                    .opacity(dim ? 0.3 : 1)
                    .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: dim)
                    .onAppear { dim = true }
                    .onDisappear { dim = false }
            } else {
                Circle().fill(color)
            }
        }
        .frame(width: 7, height: 7)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3.5 }
    }
}

extension AgentActivity {
    /// Claude Code's verbs for the tool names of the different agents.
    var verb: String {
        switch category {
        case .command: return "Bash"
        case .web: return "Web"
        case .edit: return name.lowercased().contains("delete") ? "Delete" : "Update"
        case .search: return name.lowercased().contains("list") || name.lowercased() == "ls" ? "List" : "Search"
        case .read: return "Read"
        case .other: return name
        }
    }
}

/// One tool step: `● Bash(npm test)` and under it `⎿ result`. Tap for the output or the whole change.
struct AgentActivityRow: View {
    let activity: AgentActivity
    let palette: IDEColorPalette
    @State private var expanded = false

    private var hasDiff: Bool { !activity.added.isEmpty || !activity.removed.isEmpty }

    private var dotColor: Color {
        switch activity.state {
        case .running: return Color(hex: palette.accent)
        case .done: return activity.hasProblem ? .orange : .green
        case .failed: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                AgentDot(color: dotColor, pulsing: activity.state == .running)
                (Text(activity.verb).font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    + Text(activity.detail.isEmpty ? "" : "(\(activity.detail))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground)))
                    .foregroundColor(Color(hex: palette.foreground))
                    .lineLimit(expanded ? nil : 1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if !activity.output.isEmpty {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
            }
            if !activity.summary.isEmpty && activity.todos.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("⎿")
                    Text(activity.summary).lineLimit(expanded ? nil : 1)
                }
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(activity.state == .failed ? .orange : Color(hex: palette.gutterForeground))
                .padding(.leading, 14)
            }
            if !activity.todos.isEmpty {
                AgentTodoList(todos: activity.todos, palette: palette).padding(.leading, 14)
            }
            if hasDiff {
                diffPreview.padding(.leading, 14)
            }
            if !activity.output.isEmpty && activity.todos.isEmpty {
                if expanded {
                    AgentFullOutput(output: activity.output, palette: palette).padding(.leading, 14)
                } else if let preview = activity.preview {
                    AgentPreviewLines(preview: preview, palette: palette).padding(.leading, 14)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } }
        .contextMenu {
            Button { UIPasteboard.general.string = activity.detail } label: { Label("Sao chép lệnh / đường dẫn", systemImage: "doc.on.doc") }
            if !activity.output.isEmpty {
                Button { UIPasteboard.general.string = activity.output } label: { Label("Sao chép kết quả", systemImage: "text.alignleft") }
            }
        }
    }

    private var diffPreview: some View {
        let limit = expanded ? 40 : 4
        let removed = Self.lines(activity.removed)
        let added = Self.lines(activity.added)
        let hidden = max(0, removed.count - limit) + max(0, added.count - limit)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(removed.prefix(limit).enumerated()), id: \.offset) { diffLine("−", $0.element, .red) }
            ForEach(Array(added.prefix(limit).enumerated()), id: \.offset) { diffLine("+", $0.element, .green) }
            if hidden > 0 {
                Text("… \(hidden) dòng nữa")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.28))
        .cornerRadius(6)
    }

    private func diffLine(_ mark: String, _ text: String, _ color: Color) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Text(mark).foregroundColor(color)
            Text(text.isEmpty ? " " : text).foregroundColor(Color(hex: palette.foreground)).lineLimit(expanded ? 3 : 1)
        }
        .font(.system(size: 10.5, design: .monospaced))
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.13))
    }

    private static func lines(_ text: String) -> [String] {
        text.isEmpty ? [] : text.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
    }

}

/// The first (or the erroneous) lines of a result, always visible under its step.
struct AgentPreviewLines: View {
    let preview: AgentOutputPreview
    let palette: IDEColorPalette

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Rectangle()
                .fill(preview.problem ? Color.red.opacity(0.8) : Color(hex: palette.gutterForeground).opacity(0.5))
                .frame(width: 2)
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .foregroundColor(preview.problem ? Color.orange : Color(hex: palette.foreground).opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if preview.hidden > 0 {
                    Text("… +\(preview.hidden) dòng · chạm để xem")
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
            }
            .font(.system(size: 10.5, design: .monospaced))
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The whole result, scrollable, with a copy button.
struct AgentFullOutput: View {
    let output: String
    let palette: IDEColorPalette
    @State private var copied = false

    private var shown: String {
        let all = output.components(separatedBy: "\n")
        return all.count <= 400 ? output : all.prefix(400).joined(separator: "\n") + "\n… \(all.count - 400) dòng nữa"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ScrollView([.horizontal, .vertical], showsIndicators: true) {
                Text(shown)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(hex: palette.foreground))
                    .textSelection(.enabled)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            Button {
                UIPasteboard.general.string = output
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Label(copied ? "Đã chép" : "Sao chép", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundColor(copied ? .green : Color(hex: palette.accent))
            .padding(6)
        }
        .background(Color.black.opacity(0.28))
        .cornerRadius(6)
    }
}

/// Parsed unified diffs of tool outputs, so a redraw does not parse the same text again.
@MainActor
enum AgentDiffParseCache {
    private static var cache: [Int: [DiffRow]] = [:]
    private static var misses: Set<Int> = []

    static func rows(for output: String) -> [DiffRow]? {
        guard output.contains("@@ -") else { return nil }
        let key = output.hashValue
        if let rows = cache[key] { return rows }
        if misses.contains(key) { return nil }
        if cache.count + misses.count > 128 { cache.removeAll(); misses.removeAll() }
        guard let rows = AgentDiffEngine.parseUnified(output), !rows.isEmpty else { misses.insert(key); return nil }
        cache[key] = rows
        return rows
    }

    /// After a memory warning; diffs are parsed again when drawn.
    static func removeAll() {
        cache.removeAll()
        misses.removeAll()
    }
}

/// A command's output: its last lines (or the error) until it is expanded; a diff is drawn as one.
struct AgentCommandOutput: View {
    let output: String
    let failed: Bool
    let palette: IDEColorPalette
    @State private var expanded = false

    var body: some View {
        if let rows = AgentDiffParseCache.rows(for: output) {
            // A diff a tool printed (an edit, git diff): red / green rows like the edit cards, not raw text.
            AgentDiffView(rows: rows, palette: palette, collapsedLimit: 24)
        } else {
            plain
        }
    }

    private var plain: some View {
        let preview = AgentOutputPreview.make(output: output, failed: failed, scanForErrors: true, fromEnd: true, count: 4)
        return VStack(alignment: .leading, spacing: 4) {
            if expanded {
                AgentFullOutput(output: output, palette: palette)
            } else {
                AgentPreviewLines(preview: preview, palette: palette)
            }
            if expanded || preview.hidden > 0 {
                Button(expanded ? "Thu gọn" : "Xem toàn bộ") { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } }
                    .font(.system(size: 10.5, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundColor(Color(hex: palette.accent))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !expanded { withAnimation(.easeOut(duration: 0.18)) { expanded = true } } }
    }
}

/// A run of steps. Finished long runs fold into one line ("Đọc 4 file · chạy 2 lệnh"); a running one shows its tail.
struct AgentStepGroup: View {
    let steps: [AgentActivity]
    let palette: IDEColorPalette
    @State private var showAll = false

    private static let foldAbove = 4

    var body: some View {
        let running = steps.contains { $0.state == .running }
        let folds = steps.count > Self.foldAbove
        // Edits and plans stay visible in a folded run: they are what the user wants to check.
        let visible: [AgentActivity] = {
            if showAll || !folds { return steps }
            if running { return Array(steps.suffix(3)) }
            return steps.filter { !$0.added.isEmpty || !$0.removed.isEmpty || !$0.todos.isEmpty || $0.hasProblem }
        }()
        VStack(alignment: .leading, spacing: 7) {
            if folds {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { showAll.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showAll ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                        Text(running ? "\(steps.count) bước" : AgentActivity.overview(steps))
                            .font(.system(size: 11, weight: .semibold))
                        if steps.contains(where: { $0.hasProblem }) {
                            Text("· \(steps.filter { $0.hasProblem }.count) lỗi")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.orange)
                        }
                    }
                    .foregroundColor(Color(hex: palette.gutterForeground))
                }
                .buttonStyle(.plain)
            }
            ForEach(visible) { AgentActivityRow(activity: $0, palette: palette) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AgentTodoList: View {
    let todos: [AgentActivity.Todo]
    let palette: IDEColorPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Kế hoạch \(todos.filter { $0.status == "completed" }.count)/\(todos.count)")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color(hex: palette.gutterForeground))
            ForEach(Array(todos.enumerated()), id: \.offset) { _, todo in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: todo.status == "completed" ? "checkmark.square.fill"
                          : (todo.status == "in_progress" ? "arrow.right.square.fill" : "square"))
                        .foregroundColor(todo.status == "completed" ? .green
                                         : (todo.status == "in_progress" ? Color(hex: palette.accent) : Color(hex: palette.gutterForeground)))
                    Text(todo.text)
                        .strikethrough(todo.status == "completed")
                        .fontWeight(todo.status == "in_progress" ? .semibold : .regular)
                        .foregroundColor(todo.status == "completed" ? Color(hex: palette.gutterForeground) : Color(hex: palette.foreground))
                }
                .font(.system(size: 11.5))
            }
        }
    }
}

private struct AgentThinkingRow: View {
    let text: String
    let palette: IDEColorPalette
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("✻")
                    Text("Đã suy nghĩ")
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(hex: palette.gutterForeground))
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text)
                    .font(.system(size: 11).italic())
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Why the agent stopped, in plain words, with what can be done about it.
struct AgentStopCard: View {
    let info: AgentStopInfo
    let palette: IDEColorPalette
    var onContinue: (() -> Void)?
    var onRetry: (() -> Void)?
    var onChangeModel: (() -> Void)?
    @State private var showRaw = false

    private var look: (icon: String, color: Color) {
        switch info.kind {
        case .policy: return ("hand.raised.fill", .orange)
        case .quota: return ("hourglass", .orange)
        case .auth, .signInCopilot, .signInClaude: return ("person.badge.key.fill", Color(hex: palette.accent))
        case .network: return ("wifi.exclamationmark", .orange)
        case .tooLarge: return ("doc.badge.ellipsis", .orange)
        case .model, .empty: return ("questionmark.circle.fill", .orange)
        case .roundLimit, .unfinished: return ("pause.circle.fill", Color(hex: palette.accent))
        case .error: return ("xmark.octagon.fill", .red)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: look.icon).foregroundColor(look.color)
                Text(info.title).fontWeight(.bold).foregroundColor(Color(hex: palette.foreground))
            }
            .font(.system(size: 12))
            Text(info.detail)
                .font(.system(size: 11.5))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .fixedSize(horizontal: false, vertical: true)
            if !info.raw.isEmpty {
                Button(showRaw ? "Ẩn thông báo gốc" : "Thông báo gốc") { showRaw.toggle() }
                    .font(.system(size: 10.5, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundColor(Color(hex: palette.accent))
                if showRaw {
                    Text(info.raw)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if info.kind == .signInCopilot { AgentCopilotSignIn(palette: palette) }
            if info.kind == .signInClaude { AgentClaudeSignIn(palette: palette, expired: true) }
            HStack(spacing: 8) {
                if info.kind.canContinue, let onContinue { button("Tiếp tục", "play.fill", prominent: true, onContinue) }
                if info.kind.canRetry, let onRetry { button("Thử lại", "arrow.clockwise", prominent: !info.kind.canContinue, onRetry) }
                if info.kind.suggestsModelChange, let onChangeModel { button("Đổi model", "arrow.left.arrow.right", prominent: false, onChangeModel) }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.color.opacity(0.1))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(look.color.opacity(0.45), lineWidth: 1))
        .cornerRadius(9)
    }

    private func button(_ title: String, _ icon: String, prominent: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(prominent ? look.color.opacity(0.9) : Color(hex: palette.currentLineBackground))
                .foregroundColor(prominent ? .black : Color(hex: palette.foreground))
                .cornerRadius(7)
        }
        .buttonStyle(.plain)
    }
}

/// The CLI's own device sign-in, right where the message failed.
private struct AgentCopilotSignIn: View {
    let palette: IDEColorPalette
    @ObservedObject private var copilot = CopilotCLIService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if copilot.loggingIn {
                if !copilot.loginCode.isEmpty {
                    HStack(spacing: 10) {
                        Text(copilot.loginCode)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: palette.foreground))
                            .textSelection(.enabled)
                        Button("Sao chép") { UIPasteboard.general.string = copilot.loginCode }
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                if let url = copilot.loginURL {
                    Link(destination: url) { Label("Mở trang GitHub", systemImage: "safari").font(.system(size: 11.5, weight: .semibold)) }
                }
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Button("Huỷ") { copilot.cancelLogin() }.font(.system(size: 11)).foregroundColor(.red)
                }
            } else {
                Button {
                    Task { await copilot.beginLogin() }
                } label: {
                    Label(copilot.isInstalling ? "Đang cài Copilot CLI…" : "Đăng nhập GitHub Copilot", systemImage: "person.badge.key")
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(hex: palette.accent))
                        .foregroundColor(.black)
                        .cornerRadius(8)
                }
                .buttonStyle(.plain)
                .disabled(copilot.isInstalling)
            }
            if !copilot.loginMessage.isEmpty {
                Text(copilot.loginMessage)
                    .font(.system(size: 10.5))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Which agent answered, and with which model.
struct AgentReplyHeader: View {
    let title: String
    let model: String
    let palette: IDEColorPalette
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Text("✻").font(.system(size: 12, weight: .bold))
            Text(title).font(.system(size: 10.5, weight: .bold))
            if !model.isEmpty {
                Text(model)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundColor(tint)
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

/// The line under the chat while an agent works: animated mark, current phase with a light sweeping over it,
/// elapsed time and characters received. Tapping it opens the run details, when there are any.
struct AgentStatusLine: View {
    let status: String
    let startedAt: () -> Date?
    let received: () -> Int
    let palette: IDEColorPalette
    let tint: Color
    var onTap: (() -> Void)?

    private static let frames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    var body: some View {
        Button { onTap?() } label: {
            // Only the glyph (5 Hz) and the meter (1 Hz) are re-rendered by timelines; the shimmer runs as a
            // render-server animation. One 10 Hz timeline around everything rebuilt the whole row while text streamed.
            HStack(spacing: 7) {
                TimelineView(.periodic(from: .now, by: 0.2)) { timeline in
                    Text(Self.frames[Int(timeline.date.timeIntervalSinceReferenceDate / 0.2) % Self.frames.count])
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(tint)
                        .frame(width: 15)
                }
                AgentShimmerText(text: status, color: Color(hex: palette.foreground))
                Spacer(minLength: 4)
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    Text(meter(at: timeline.date))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
                if onTap != nil {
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
        .accessibilityLabel(status)
    }

    private func meter(at date: Date) -> String {
        guard let start = startedAt() else { return "" }
        let elapsed = Int(max(0, date.timeIntervalSince(start)))
        let time = elapsed < 60 ? "\(elapsed)s" : "\(elapsed / 60)m\(elapsed % 60)s"
        let count = received()
        return count > 0 ? "\(time) · ↓\(count >= 1000 ? String(format: "%.1fk", Double(count) / 1000) : "\(count)")" : time
    }
}

/// The status text with a light band sweeping across it (Core Animation drives the offset; no per-frame body).
struct AgentShimmerText: View {
    let text: String
    let color: Color
    @State private var sweep = false

    var body: some View {
        let label = Text(text)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
        label
            .foregroundColor(color.opacity(0.65))
            .overlay(
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, color, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: max(24, proxy.size.width * 0.6))
                        .offset(x: sweep ? proxy.size.width : -proxy.size.width * 0.6)
                        .animation(.linear(duration: 1.8).repeatForever(autoreverses: false), value: sweep)
                }
                .mask(label)
                .allowsHitTesting(false)
            )
            .onAppear { sweep = true }
            .onDisappear { sweep = false }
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
