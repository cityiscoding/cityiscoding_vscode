import SwiftUI
import UIKit

/// Source control of a real repository: what changed, what is not on GitHub yet, the history, and what the last
/// command answered.
struct GitRealPanel: View {
    let root: URL
    let palette: IDEColorPalette
    /// Saves the editor before a command and reloads it after one that changes files.
    let saveEditors: () -> Void
    let reloadEditors: () -> Void
    /// A commit or pull succeeded: the explorer's change marks start over.
    let committed: () -> Void
    let openFile: (String) -> Void

    @ObservedObject private var git = VMGitService.shared
    @ObservedObject private var vm = VMGuestSSH.shared
    @State private var message = ""
    @State private var expanded: String?
    @State private var diff = ""
    @State private var showOutput = false
    @State private var newName = ""
    @State private var prompt: Prompt?

    private enum Prompt: String, Identifiable {
        case branch, remote
        var id: String { rawValue }
    }

    private var snapshot: GitRepoSnapshot { git.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !git.problem.isEmpty {
                Text(git.problem).font(.system(size: 11)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            syncState
            if let prompt { inputRow(prompt) }
            missingWarning
            commitBox
            if let outcome = git.outcome { outcomeCard(outcome) }
            changes
            history
        }
        .task(id: root) { await git.refresh(root) }
        .onChange(of: vm.isConnected) { _ in Task { await git.refresh(root) } }
    }

    /// Committing everything also commits deletions: files missing here would disappear from GitHub.
    @ViewBuilder
    private var missingWarning: some View {
        let missing = snapshot.changes.filter { $0.badge == "D" && !$0.staged }.count
        if missing > 0 {
            VStack(alignment: .leading, spacing: 5) {
                Label("\(missing) file có trong git nhưng không có ở đây: commit sẽ XOÁ chúng.", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Khôi phục \(missing) file thiếu") { act(resetsMarks: false) { await git.restoreMissing(root: root) } }
                    .font(.system(size: 11, weight: .bold))
                    .disabled(!git.busy.isEmpty)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(snapshot.branches, id: \.self) { branch in
                    Button {
                        act { await git.checkout(branch, create: false, root: root) }
                    } label: {
                        if branch == snapshot.branch { Label(branch, systemImage: "checkmark") } else { Text(branch) }
                    }
                }
                Button { newName = ""; prompt = .branch } label: { Label("Tạo nhánh mới…", systemImage: "plus") }
                Button { newName = snapshot.remote; prompt = .remote } label: { Label("Đổi địa chỉ remote…", systemImage: "link") }
            } label: {
                Label(snapshot.branch.isEmpty ? "git" : snapshot.branch, systemImage: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: palette.foreground))
            }
            Spacer(minLength: 4)
            if let url = snapshot.webURL {
                Link(destination: url) {
                    Label(snapshot.githubSlug ?? "", systemImage: "arrow.up.right.square")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
            }
            Button { Task { await git.refresh(root) } } label: { Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .semibold)) }
        }
    }

    private var syncState: some View {
        HStack(spacing: 6) {
            if snapshot.remote.isEmpty {
                chip("Chưa có remote", "exclamationmark.triangle", .orange)
            } else if snapshot.unpushedCount > 0 {
                chip("\(snapshot.unpushedCount) commit CHƯA đẩy lên GitHub", "arrow.up.circle.fill", .orange)
            } else if !snapshot.branch.isEmpty {
                chip("Đã đồng bộ với remote", "checkmark.circle.fill", .green)
            }
            if snapshot.behind > 0 { chip("\(snapshot.behind) commit mới trên GitHub", "arrow.down.circle.fill", Color(hex: palette.accent)) }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ text: String, _ icon: String, _ color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 10.5, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.14))
            .cornerRadius(6)
    }

    private func inputRow(_ kind: Prompt) -> some View {
        HStack(spacing: 6) {
            TextField(kind == .branch ? "tên-nhánh-mới" : "https://github.com/chủ/repo.git", text: $newName)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .font(.system(size: 12, design: .monospaced))
                .padding(7)
                .background(Color(hex: palette.editorBackground))
                .cornerRadius(6)
            Button("OK") {
                let value = newName.trimmingCharacters(in: .whitespaces)
                prompt = nil
                guard !value.isEmpty else { return }
                act {
                    kind == .branch ? await git.checkout(value, create: true, root: root) : await git.setRemote(value, root: root)
                }
            }
            Button("Huỷ") { prompt = nil }
        }
        .font(.system(size: 11, weight: .semibold))
    }

    private var commitBox: some View {
        let hasMessage = !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canCommit = hasMessage && !snapshot.changes.isEmpty && !snapshot.changesPending && git.busy.isEmpty
        return VStack(spacing: 6) {
            TextField("Nội dung commit…", text: $message)
                .font(.system(size: 12.5))
                .padding(8)
                .background(Color(hex: palette.editorBackground))
                .foregroundColor(Color(hex: palette.foreground))
                .cornerRadius(7)
            button("Commit & Push", "arrow.up.circle.fill", fill: Color.green.opacity(0.9), text: .black, enabled: canCommit) {
                let text = message
                act(resetsMarks: true) {
                    let ok = await git.commitAndPush(text, root: root)
                    if ok { message = "" }
                    return ok
                }
            }
            HStack(spacing: 6) {
                button("Commit", "checkmark", fill: Color(hex: palette.currentLineBackground), text: Color(hex: palette.foreground), enabled: canCommit) {
                    let text = message
                    act(resetsMarks: true) {
                        let ok = await git.commit(text, root: root)
                        if ok { message = "" }
                        return ok
                    }
                }
                button("Pull", "arrow.down", fill: Color(hex: palette.currentLineBackground), text: Color(hex: palette.foreground),
                       enabled: git.busy.isEmpty) { act(resetsMarks: true) { await git.pull(root: root) } }
                button("Push" + (snapshot.unpushedCount > 0 ? " \(snapshot.unpushedCount)" : ""), "arrow.up",
                       fill: Color(hex: palette.currentLineBackground), text: Color(hex: palette.foreground),
                       enabled: git.busy.isEmpty) { act { await git.push(root: root) } }
            }
            if !git.busy.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.7)
                    Text("Đang \(git.busy)…").font(.system(size: 11)).foregroundColor(Color(hex: palette.gutterForeground))
                    Spacer()
                }
            }
        }
    }

    private func button(_ title: String, _ icon: String, fill: Color, text: Color, enabled: Bool,
                        _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5, weight: .bold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(fill)
                .foregroundColor(text)
                .cornerRadius(8)
                .opacity(enabled ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func outcomeCard(_ outcome: VMGitService.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(outcome.title + (outcome.ok ? " thành công" : " thất bại"),
                  systemImage: outcome.ok ? "checkmark.seal.fill" : "xmark.octagon.fill")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(outcome.ok ? .green : .red)
            if !outcome.hint.isEmpty {
                Text(outcome.hint).font(.system(size: 11.5)).foregroundColor(Color(hex: palette.foreground))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !outcome.output.isEmpty {
                AgentCommandOutput(output: outcome.output, failed: !outcome.ok, palette: palette)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((outcome.ok ? Color.green : Color.red).opacity(0.08))
        .cornerRadius(9)
    }

    private var changes: some View {
        VStack(alignment: .leading, spacing: 3) {
            sectionTitle(snapshot.changesPending ? "THAY ĐỔI (đang đọc…)" : "THAY ĐỔI (\(max(snapshot.changesTotal, snapshot.changes.count)))")
            if snapshot.changesPending {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.7)
                    Text("Đang kiểm tra các tệp đã sửa (dự án lớn mất vài giây lần đầu)…")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            if max(snapshot.changesTotal, snapshot.changes.count) > 200 {
                Text("Hiện 200 thay đổi đầu tiên. Thêm thư mục lớn vào .gitignore để danh sách gọn hơn.")
                    .font(.system(size: 10))
                    .foregroundColor(Color(hex: palette.gutterForeground))
            }
            LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(snapshot.changes.prefix(200)) { change in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(change.badge)
                            .font(.system(size: 10, weight: .black, design: .monospaced))
                            .foregroundColor(color(change.badge))
                            .frame(width: 13)
                        Text(change.path)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(Color(hex: palette.foreground))
                            .lineLimit(1)
                            .truncationMode(.head)
                        Spacer(minLength: 0)
                        Image(systemName: expanded == change.path ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture { toggle(change) }
                    .contextMenu {
                        Button { openFile(change.path) } label: { Label("Mở file", systemImage: "doc.text") }
                        Button(role: .destructive) {
                            act { await git.discard(change.path, untracked: change.badge == "U", root: root) }
                        } label: { Label("Bỏ thay đổi", systemImage: "arrow.uturn.backward") }
                    }
                    if expanded == change.path {
                        if let rows = AgentDiffParseCache.rows(for: diff) {
                            AgentDiffView(rows: rows, palette: palette, collapsedLimit: 60) { _ in openFile(change.path) }
                        } else {
                            AgentFullOutput(output: diff.isEmpty ? "Đang đọc…" : diff, palette: palette)
                        }
                    }
                }
            }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("LỊCH SỬ")
            ForEach(snapshot.commits) { commit in
                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(commit.unpushed ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                        .padding(.top, 5)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(commit.subject)
                            .font(.system(size: 12))
                            .foregroundColor(Color(hex: palette.foreground))
                            .lineLimit(2)
                        Text("\(commit.sha) · \(commit.author) · \(commit.when)" + (commit.unpushed ? " · chưa đẩy" : ""))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(commit.unpushed ? .orange : Color(hex: palette.gutterForeground))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .contextMenu {
                    Button { UIPasteboard.general.string = commit.sha } label: { Label("Sao chép mã commit", systemImage: "doc.on.doc") }
                    if !commit.unpushed, let url = snapshot.webURL {
                        Button {
                            UIApplication.shared.open(url.appendingPathComponent("commit/" + commit.sha))
                        } label: { Label("Xem trên GitHub", systemImage: "safari") }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(Color(hex: palette.gutterForeground))
            .padding(.top, 4)
    }

    private func color(_ badge: String) -> Color {
        switch badge {
        case "A", "U": return .green
        case "D", "!": return .red
        default: return .orange
        }
    }

    private func toggle(_ change: GitRepoSnapshot.Change) {
        if expanded == change.path {
            expanded = nil
            return
        }
        expanded = change.path
        diff = ""
        Task {
            let text = await git.diff(change, root: root)
            if expanded == change.path { diff = text }
        }
    }

    private func act(resetsMarks: Bool = false, _ operation: @escaping () async -> Bool) {
        saveEditors()
        Task {
            let ok = await operation()
            reloadEditors()
            if ok && resetsMarks { committed() }
        }
    }
}

/// Offered for a folder without `.git` (a downloaded archive): turn it into a real repository, files untouched.
struct GitAdoptCard: View {
    let root: URL
    let suggested: String
    let branch: String
    let palette: IDEColorPalette
    let adopted: () -> Void

    @ObservedObject private var git = VMGitService.shared
    @ObservedObject private var vm = VMGuestSSH.shared
    @State private var repository = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Kết nối dự án với kho GitHub")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(Color(hex: palette.foreground))
            Text("Tải lịch sử commit từ GitHub và giữ nguyên mọi file của bạn: phần khác biệt hiện thành thay đổi để commit / push. Thư mục cache (.npm, .cache…) được bỏ qua.")
                .font(.system(size: 10.5))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .fixedSize(horizontal: false, vertical: true)
            TextField("chủ/repo hoặc link GitHub", text: $repository)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .font(.system(size: 12, design: .monospaced))
                .padding(8)
                .background(Color(hex: palette.editorBackground))
                .cornerRadius(7)
            Button {
                Task { if await git.adopt(remote: repository, branch: branch, root: root) { adopted() } }
            } label: {
                HStack(spacing: 6) {
                    if !git.busy.isEmpty { ProgressView().scaleEffect(0.7) }
                    Label(vm.isConnected ? (git.busy == VMGitService.adoptTitle ? "Đang kết nối…" : "Kết nối kho Git") : "Cần máy ảo đang chạy (tab Terminal)", systemImage: "link")
                        .font(.system(size: 11.5, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color(hex: palette.accent))
                .foregroundColor(.white)
                .cornerRadius(8)
            }
            .buttonStyle(.plain)
            .disabled(!vm.isConnected || repository.isEmpty || !git.busy.isEmpty)
            if let outcome = git.outcome, outcome.title == VMGitService.adoptTitle {
                Text(outcome.hint.isEmpty ? String(outcome.output.suffix(400)) : outcome.hint)
                    .font(.system(size: 10.5))
                    .foregroundColor(outcome.ok ? .green : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(Color(hex: palette.currentLineBackground))
        .cornerRadius(9)
        .onAppear { if repository.isEmpty { repository = GitParsing.githubSlug(suggested) ?? suggested } }
    }
}
