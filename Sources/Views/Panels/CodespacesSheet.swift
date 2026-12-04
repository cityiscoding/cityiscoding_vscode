import SwiftUI
import UIKit

/// GitHub Codespaces and git clone. Your codespaces come first, grouped by repository (a repository can have several,
/// each with its own name, branch and machine): one tap starts a stopped one, waits for it, starts the VM if needed
/// and opens its terminal or copies its project into the Explorer, each step shown on its row. Below, your
/// repositories are listed ready to pick (search, or paste owner/repo or a link) for a new codespace or a clone.
struct CodespacesSheet: View {
    let suggestedRepository: String
    /// The projects folder a clone goes into.
    let parent: URL
    @ObservedObject var gitService: GitService
    let onOpenProject: (URL) -> Void

    @ObservedObject private var service = CodespacesService.shared
    @ObservedObject private var projects = CodespaceWorkspaceService.shared
    @ObservedObject private var terminals = AlpineTerminalManager.shared
    @ObservedObject private var github = GitHubAccountService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected = ""
    @State private var branch = ""
    @State private var folder = ""
    @State private var machine = ""
    /// Name of a new codespace (tells several codespaces of one repository apart).
    @State private var newName = ""
    @State private var deleting: GitHubCodespace?
    @State private var showAllRepos = false

    private static let shortList = 8
    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "vi")
        return formatter
    }()

    var body: some View {
        CompatibleNavigationContainer {
            ScrollViewReader { proxy in
                List {
                    statusSection
                    codespacesSection(proxy)
                    repositorySection
                    if !selected.isEmpty { actionsSection.id("actions") }
                    Section {} footer: {
                        Text("Codespaces chạy trên máy chủ GitHub và tính vào hạn mức / chi phí của tài khoản bạn; codespace tự tắt sau 30 phút không dùng. Một repo có thể có nhiều codespace (khác nhánh, cấu hình, tên). Terminal dùng gh codespace ssh chính thức (image mặc định có sẵn SSH). “Dự án” chép thư mục dự án của codespace về iPhone để xem và sửa trong Explorer: lưu là gửi lên codespace, thay đổi trong codespace được tải về khi kiểm tra. Clone về iPhone dùng git thật, tải và ghi thẳng trên iPhone (không cần máy ảo).")
                    }
                }
            }
            .navigationTitle("Codespaces & Clone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
        .task {
            if selected.isEmpty, let slug = GitHubCodespace.slug(suggestedRepository) { selected = slug }
            await service.refresh()
            if github.isSignedIn, github.repositories.isEmpty, !github.isLoadingRepos {
                await github.refreshRepositories(reset: true)
            }
            // Follows starting / stopping codespaces until the sheet closes.
            await service.follow()
        }
        .onChange(of: selected) { value in
            machine = ""
            branch = ""
            Task { await service.loadMachines(repository: value) }
        }
        .confirmationDialog("Xoá codespace “\(deleting?.displayName ?? "")”? Thay đổi chưa push sẽ mất.",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Xoá", role: .destructive) {
                if let codespace = deleting { Task { await service.delete(codespace) } }
                deleting = nil
            }
            Button("Huỷ", role: .cancel) { deleting = nil }
        }
    }

    // MARK: - Status

    @ViewBuilder
    private var statusSection: some View {
        if let clone = gitService.cloneStatus {
            Section {
                CloneStatusCard(status: clone) {
                    gitService.cloneStatus = nil
                    gitService.statusBanner = ""
                }
            }
        }
        if let failure = projects.openFailure, projects.opening == nil {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(failure).font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { projects.openFailure = nil } label: { Image(systemName: "xmark").font(.caption) }
                        .buttonStyle(.borderless)
                }
            }
        }
        if !service.creating.isEmpty || !service.message.isEmpty {
            Section {
                HStack(alignment: .top, spacing: 8) {
                    if service.creating.isEmpty {
                        Image(systemName: "info.circle").foregroundColor(.accentColor)
                    } else {
                        ProgressView()
                    }
                    Text(service.creating.isEmpty ? service.message : service.creating)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if service.creating.isEmpty {
                        Button { service.message = "" } label: { Image(systemName: "xmark").font(.caption) }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    // MARK: - Codespaces

    private struct RepositoryGroup: Identifiable {
        var id: String { repository.lowercased() }
        var repository: String
        var items: [GitHubCodespace]
    }

    /// Codespaces by repository, the most recently used repository first.
    private var groups: [RepositoryGroup] {
        var order: [String] = []
        var byKey: [String: RepositoryGroup] = [:]
        let sorted = service.codespaces.sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
        for codespace in sorted {
            let key = codespace.repository.lowercased()
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = RepositoryGroup(repository: codespace.repository, items: [])
            }
            byKey[key]?.items.append(codespace)
        }
        return order.compactMap { byKey[$0] }
    }

    private var listHeader: some View {
        HStack {
            Text("Codespaces của bạn")
            Spacer()
            if service.loading {
                ProgressView().scaleEffect(0.75)
            } else {
                Button { Task { await service.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
            }
        }
        .textCase(nil)
    }

    @ViewBuilder
    private func codespacesSection(_ proxy: ScrollViewProxy) -> some View {
        if !github.isSignedIn || service.codespaces.isEmpty {
            Section {
                if !github.isSignedIn {
                    Text("Đăng nhập GitHub (tab Git → Tài khoản GitHub) để dùng Codespaces.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else if service.loading {
                    HStack(spacing: 8) { ProgressView(); Text("Đang tải danh sách…").font(.footnote) }
                } else if !service.listError.isEmpty {
                    Text(service.listError).font(.footnote).foregroundColor(.orange)
                } else {
                    Text("Chưa có codespace nào. Chọn một repo bên dưới để tạo.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } header: {
                listHeader
            }
        } else {
            let all = groups
            ForEach(all) { group in
                Section {
                    ForEach(group.items) { codespace in
                        row(codespace)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 6) {
                        if group.id == all.first?.id { listHeader }
                        HStack(spacing: 6) {
                            Image(systemName: "book.closed").font(.system(size: 11))
                            Text(group.repository.isEmpty ? "Repo khác" : group.repository)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                            Text("· \(group.items.count) codespace").font(.system(size: 11))
                            Spacer(minLength: 4)
                            if !group.repository.isEmpty {
                                Button {
                                    selected = group.repository
                                    withAnimation { proxy.scrollTo("actions", anchor: .top) }
                                } label: {
                                    Label("Tạo thêm", systemImage: "plus.circle").font(.system(size: 11.5, weight: .semibold))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .textCase(nil)
                    }
                }
            }
            if !service.listError.isEmpty {
                Section { Text(service.listError).font(.footnote).foregroundColor(.orange) }
            }
        }
    }

    private func tint(_ codespace: GitHubCodespace) -> Color {
        if codespace.isRunning { return .green }
        if codespace.isSettling { return .orange }
        if codespace.state == "Failed" || codespace.state == "Unavailable" { return .red }
        return .gray
    }

    private func row(_ codespace: GitHubCodespace) -> some View {
        let opening = projects.opening == codespace.name
        var working = service.activity[codespace.name]
        if working == nil, opening {
            if case .working(let step) = projects.phase { working = step } else { working = "Đang mở dự án…" }
        }
        let tabs = terminals.tabs(ofCodespace: codespace.name)
        let isOpenProject = projects.active?.name == codespace.name
        let color = tint(codespace)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text(codespace.displayName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text([codespace.repository, codespace.branch].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(codespace.stateLabel)
                    .font(.system(size: 10.5, weight: .bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(color.opacity(0.15))
                    .foregroundColor(color)
                    .cornerRadius(5)
            }
            if let detail = detail(codespace) {
                Text(detail).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            if !tabs.isEmpty || isOpenProject {
                HStack(spacing: 10) {
                    if !tabs.isEmpty {
                        Label("\(tabs.count) terminal đang mở", systemImage: "terminal")
                    }
                    if isOpenProject {
                        Label("dự án đang mở trong Explorer", systemImage: "folder.fill")
                    }
                }
                .font(.caption2)
                .foregroundColor(.green)
            }
            if let working {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.8)
                    Text(working).font(.footnote).foregroundColor(.secondary)
                }
            } else if let failure = service.rowError[codespace.name] {
                Text(failure).font(.footnote).foregroundColor(.orange).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Button {
                    Task { if await service.openTerminal(codespace) { dismiss() } }
                } label: {
                    Label(codespace.isRunning ? (tabs.isEmpty ? "Mở terminal" : "Terminal mới") : "Bật & mở terminal",
                          systemImage: "terminal.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(working == nil ? 1 : 0.4))
                        .foregroundColor(.white)
                        .cornerRadius(7)
                }
                Button {
                    Task {
                        if let url = await projects.prepareProject(codespace) {
                            onOpenProject(url)
                            dismiss()
                        }
                    }
                } label: {
                    Label("Dự án", systemImage: "folder")
                        .font(.system(size: 12.5, weight: .bold))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.15))
                        .cornerRadius(7)
                }
                .accessibilityLabel("Mở dự án của codespace trong Explorer")
                Spacer(minLength: 0)
            }
            .buttonStyle(.borderless)
            .disabled(working != nil)
            HStack(spacing: 16) {
                if codespace.isRunning {
                    Button { Task { await service.stop(codespace) } } label: { Label("Dừng", systemImage: "stop.circle") }
                } else if codespace.canStart {
                    Button { Task { await service.start(codespace) } } label: { Label("Chỉ bật", systemImage: "play.circle") }
                }
                if let url = codespace.webURL {
                    Link(destination: url) { Image(systemName: "safari") }
                }
                Spacer(minLength: 0)
                Button(role: .destructive) { deleting = codespace } label: { Image(systemName: "trash") }
            }
            .font(.system(size: 12.5, weight: .semibold))
            .buttonStyle(.borderless)
            .disabled(working != nil)
        }
        .padding(.vertical, 3)
    }

    private func detail(_ codespace: GitHubCodespace) -> String? {
        var parts: [String] = []
        if !codespace.machine.isEmpty { parts.append(codespace.machine) }
        if let used = codespace.lastUsed {
            parts.append("dùng " + Self.relative.localizedString(for: used, relativeTo: Date()))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Repositories

    private var filteredRepos: [GitHubRepoItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return github.repositories }
        return github.repositories.filter {
            $0.fullName.localizedCaseInsensitiveContains(text) || $0.description.localizedCaseInsensitiveContains(text)
        }
    }

    /// owner/repo (or a link) typed in the search field that is not one of the listed repositories.
    private var typedSlug: String? {
        guard let slug = GitHubCodespace.slug(query),
              !github.repositories.contains(where: { $0.fullName.caseInsensitiveCompare(slug) == .orderedSame }) else { return nil }
        return slug
    }

    private var repositorySection: some View {
        let matches = filteredRepos
        let shown = showAllRepos ? matches : Array(matches.prefix(Self.shortList))
        return Section {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Tìm repo, hoặc dán chủ/repo hay link GitHub", text: $query)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                        .buttonStyle(.borderless)
                }
            }
            if let typed = typedSlug {
                repoRow(typed, detail: "Repo nhập tay", isPrivate: false)
            }
            ForEach(shown) { repo in
                repoRow(repo.fullName, detail: summary(repo), isPrivate: repo.isPrivate)
            }
            if matches.count > shown.count {
                Button("Xem thêm \(matches.count - shown.count) repo") { showAllRepos = true }
                    .font(.footnote)
            } else if github.hasMoreRepoPages && query.isEmpty {
                Button("Tải thêm repo") { Task { await github.refreshRepositories(reset: false) } }
                    .font(.footnote)
                    .disabled(github.isLoadingRepos)
            }
            if github.isLoadingRepos {
                HStack(spacing: 8) { ProgressView(); Text("Đang tải repo của bạn…").font(.footnote) }
            } else if github.isSignedIn && github.repositories.isEmpty {
                Button("Tải danh sách repo") { Task { await github.refreshRepositories(reset: true) } }
            } else if !github.isSignedIn {
                Text("Chưa đăng nhập GitHub: chỉ dùng được repo công khai nhập tay.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Chọn repo (tạo codespace hoặc clone)").textCase(nil)
        }
    }

    private func summary(_ repo: GitHubRepoItem) -> String {
        let parts = [repo.language, "cập nhật " + Self.relative.localizedString(for: repo.updatedAt, relativeTo: Date())]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func repoRow(_ name: String, detail: String, isPrivate: Bool) -> some View {
        let count = service.codespaces.filter { $0.repository.caseInsensitiveCompare(name) == .orderedSame }.count
        let isSelected = selected.caseInsensitiveCompare(name) == .orderedSame
        return Button {
            selected = name
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isPrivate ? "lock.fill" : "book.closed")
                    .font(.system(size: 12))
                    .foregroundColor(isPrivate ? .orange : .secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13.5, weight: .semibold)).foregroundColor(.primary).lineLimit(1)
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundColor(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if count > 0 {
                    Text("\(count) codespace")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15))
                        .foregroundColor(.green)
                        .cornerRadius(4)
                }
                if isSelected {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                }
            }
        }
    }

    // MARK: - Actions on the chosen repository

    private var actionsSection: some View {
        let existing = service.codespaces.filter { $0.repository.caseInsensitiveCompare(selected) == .orderedSame }.count
        return Section {
            if existing > 0 {
                Text("Repo này đã có \(existing) codespace (danh sách ở trên). Tạo thêm codespace mới khi cần nhánh hay cấu hình khác: đặt tên để dễ phân biệt.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            TextField("Tên codespace (tuỳ chọn, vd: fix-login)", text: $newName)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            TextField("Nhánh (bỏ trống = nhánh mặc định)", text: $branch)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            if !service.machines.isEmpty, service.machinesFor.caseInsensitiveCompare(selected) == .orderedSame {
                Picker("Cấu hình máy", selection: $machine) {
                    Text("Mặc định của repo").tag("")
                    ForEach(service.machines) { Text($0.label).tag($0.name) }
                }
            }
            Button {
                let repository = selected, ref = branch, kind = machine, label = newName
                Task {
                    if await service.createAndOpenTerminal(repository: repository, branch: ref, machine: kind, displayName: label) {
                        newName = ""
                        dismiss()
                    }
                }
            } label: {
                Label(existing > 0 ? "Tạo thêm codespace và mở terminal" : "Tạo codespace và mở terminal", systemImage: "terminal.fill")
            }
            .disabled(!service.creating.isEmpty || !github.isSignedIn)
            Button {
                let repository = selected, ref = branch, kind = machine, label = newName
                Task {
                    if await service.create(repository: repository, branch: ref, machine: kind, displayName: label) != nil { newName = "" }
                }
            } label: {
                Label(existing > 0 ? "Chỉ tạo thêm codespace" : "Chỉ tạo codespace", systemImage: "cloud")
            }
            .disabled(!service.creating.isEmpty || !github.isSignedIn)
            TextField("Thư mục trên iPhone (bỏ trống = tên repo)", text: $folder)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            Button {
                let repository = selected, ref = branch.trimmingCharacters(in: .whitespaces), name = folder
                Task {
                    if let url = await gitService.cloneGitHubRepository(repoInput: repository, into: parent,
                                                                        branchOverride: ref.isEmpty ? nil : ref,
                                                                        folderName: name) {
                        onOpenProject(url)
                        dismiss()
                    }
                }
            } label: {
                HStack {
                    Label("Clone về iPhone (git thật)", systemImage: "square.and.arrow.down")
                    if gitService.isBusy { Spacer(); ProgressView() }
                }
            }
            .disabled(gitService.isBusy)
            if gitService.cloneStatus == nil, !gitService.statusBanner.isEmpty {
                Text(gitService.statusBanner).font(.footnote).foregroundColor(.secondary).textSelection(.enabled)
            }
        } header: {
            Text(selected).textCase(nil)
        }
    }
}
