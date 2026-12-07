import SafariServices
import SwiftUI
import UIKit

private struct GitHubSafariURLItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct InAppSafariBrowserView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.dismissButtonStyle = .done
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

private enum GitHubRepoFilterMode: Int, CaseIterable, Identifiable {
    case all = 0
    case privateOnly = 1
    case publicOnly = 2
    case orgOnly = 3
    case starred = 4

    var id: Int { rawValue }

    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .privateOnly: return "lock.fill"
        case .publicOnly: return "globe"
        case .orgOnly: return "building.2.fill"
        case .starred: return "star.fill"
        }
    }

    func title(using preferences: EditorPreferences) -> String {
        switch self {
        case .all: return preferences.tr("Tất cả", "All")
        case .privateOnly: return "Private"
        case .publicOnly: return "Public"
        case .orgOnly: return "Org"
        case .starred: return "Starred"
        }
    }
}

public struct GitHubAccountAndReposSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var githubAuth: GitHubAccountService
    @ObservedObject var gitService: GitService
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var liveServer: LiveServerService
    @ObservedObject var preferences: EditorPreferences

    @State private var selectedTab: Int
    @State private var patInput: String = ""
    @State private var showCustomOAuthConfig: Bool = false
    @State private var safariTarget: GitHubSafariURLItem? = nil

    // Repositories Tab State
    @State private var repoSearchText: String = ""
    @State private var repoFilter: GitHubRepoFilterMode = .all
    @State private var quickCloneInput: String = ""
    @State private var selectedBranchMap: [String: String] = [:]
    @State private var repoBranchesMap: [String: [String]] = [:]
    @State private var loadingBranchesFor: String? = nil
    @State private var cloningRepoName: String? = nil

    // Publish & PR Tab State
    @State private var publishRepoName: String = ""
    @State private var publishDescription: String = ""
    @State private var publishIsPrivate: Bool = true
    @State private var publishedRepoURLString: String? = nil

    @State private var prTitleInput: String = ""
    @State private var prBodyInput: String = ""
    @State private var prBaseBranch: String = "main"
    @State private var createdPRURLString: String? = nil

    public init(
        githubAuth: GitHubAccountService,
        gitService: GitService,
        workspace: WorkspaceManager,
        liveServer: LiveServerService,
        preferences: EditorPreferences,
        initialTab: Int = 0
    ) {
        self.githubAuth = githubAuth
        self.gitService = gitService
        self.workspace = workspace
        self.liveServer = liveServer
        self.preferences = preferences
        _selectedTab = State(initialValue: min(max(0, initialTab), 2))
    }

    public var body: some View {
        CompatibleNavigationContainer {
            ZStack {
                Color(uiColor: .systemGroupedBackground)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        Picker("", selection: $selectedTab) {
                            Text(preferences.tr("Tài khoản", "Accounts")).tag(0)
                            Text(preferences.tr("Kho Repo", "Repositories")).tag(1)
                            Text("Publish & PR").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        Divider()
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground))

                    if selectedTab == 0 {
                        accountsTabView
                    } else if selectedTab == 1 {
                        repositoriesTabView
                    } else {
                        publishAndPRTabView
                    }
                }
            }
            .navigationTitle("GitHub Integration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(preferences.tr("Đóng", "Done")) {
                        dismiss()
                    }
                }
            }
            .sheet(item: $safariTarget) { item in
                InAppSafariBrowserView(url: item.url)
                    .ignoresSafeArea()
            }
            .onAppear {
                if publishRepoName.isEmpty {
                    let sanitized = workspace.workspaceDisplayName
                        .replacingOccurrences(of: " ", with: "-")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    publishRepoName = sanitized.isEmpty ? "my-cityiscoding-project" : sanitized
                }
                if githubAuth.isSignedIn && githubAuth.repositories.isEmpty && !githubAuth.isLoadingRepos {
                    Task { @MainActor () -> Void in
                        await githubAuth.refreshRepositories(reset: true)
                    }
                }
                Task { @MainActor () -> Void in
                    await gitService.refreshStatus(workspaceRoot: workspace.rootURL, sshService: nil)
                }
            }
        }
    }

    // MARK: - Tab 0: GitHub Account & OAuth / PAT
    private var accountsTabView: some View {
        Form {
            if let err = githubAuth.errorMessage, !err.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                    }
                }
            }

            if !githubAuth.statusMessage.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(githubAuth.statusMessage)
                            .font(.system(size: 12.5))
                            .foregroundColor(.primary)
                    }
                }
            }

            if !githubAuth.accounts.isEmpty {
                Section(preferences.tr("Tài khoản GitHub Đang Kết Nối", "Connected GitHub Accounts")) {
                    ForEach(githubAuth.accounts) { acct in
                        let isActive = (acct.id == githubAuth.activeAccount?.id)
                        HStack(spacing: 10) {
                            Button {
                                githubAuth.switchActiveAccount(to: acct.id)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: isActive ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                                        .font(.system(size: 22))
                                        .foregroundColor(isActive ? .green : .secondary)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text("@\(acct.login)")
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundColor(.primary)

                                            HStack(spacing: 3.5) {
                                                Image(systemName: acct.hasPrivateRepoAccess ? "lock.fill" : "globe")
                                                    .font(.system(size: 9.5, weight: .bold))
                                                Text(acct.hasPrivateRepoAccess ? "Private + Public" : "Public Only")
                                                    .font(.system(size: 10, weight: .bold))
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background((acct.hasPrivateRepoAccess ? Color.green : Color.orange).opacity(0.16))
                                            .foregroundColor(acct.hasPrivateRepoAccess ? .green : .orange)
                                            .cornerRadius(4)
                                        }

                                        if !acct.name.isEmpty && acct.name != acct.login {
                                            Text("\(acct.name) • \(acct.email)")
                                                .font(.system(size: 11.5))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        } else {
                                            Text(acct.email)
                                                .font(.system(size: 11.5))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }

                                        Text("Scopes: \(acct.scopesSummary)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .buttonStyle(.borderless)

                            Spacer()

                            Button {
                                githubAuth.signOutAccount(id: acct.id)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 3)
                    }

                    IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                        selectedTab = 1
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                            Text(preferences.tr("Mở Kho Repo (Private & Public)", "Browse Private & Public Repos"))
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                switch githubAuth.deviceFlowState {
                case .idle:
                    IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                        githubAuth.startDeviceFlow()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "safari")
                            Text(preferences.tr("Đăng nhập 1-Chạm qua GitHub Browser", "1-Tap Sign In via GitHub Browser"))
                        }
                    }
                    .padding(.vertical, 2)

                case .requestingCode:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(preferences.tr("Đang lấy mã xác nhận từ GitHub...", "Requesting GitHub device code..."))
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    }

                case .awaitingUser(let userCode, let verificationURI, _):
                    VStack(alignment: .leading, spacing: 10) {
                        Text(preferences.tr(
                            "Bước 1: Mã đã tự copy vào Clipboard. Bước 2: Mở GitHub & dán mã để cấp quyền:",
                            "Step 1: Code copied to clipboard. Step 2: Open GitHub and enter this code:"
                        ))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)

                        HStack {
                            Text(userCode)
                                .font(.system(size: 22, weight: .bold, design: .monospaced))
                                .foregroundColor(.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.blue.opacity(0.14))
                                .cornerRadius(8)

                            Spacer()

                            IDEPillButton(prominence: .secondary, tint: .blue) {
                                UIPasteboard.general.string = userCode
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "doc.on.doc")
                                    Text(preferences.tr("Copy Mã", "Copy"))
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true, compact: true) {
                                if let target = URL(string: verificationURI) {
                                    safariTarget = GitHubSafariURLItem(url: target)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "safari")
                                    Text(preferences.tr("Mở GitHub Xác nhận", "Authorize GitHub"))
                                }
                            }

                            IDEActionButton(prominence: .destructive, tint: .red, fullWidth: true, compact: true) {
                                githubAuth.cancelDeviceFlow()
                            } label: {
                                Text(preferences.tr("Hủy", "Cancel"))
                            }
                        }

                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.85)
                            Text(preferences.tr("Đang chờ bạn xác nhận trên trình duyệt...", "Waiting for GitHub browser authorization..."))
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                case .authorized(let login):
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(preferences.tr("Đã kết nối thành công @\(login)!", "Successfully authorized @\(login)!"))
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        IDEPillButton(prominence: .secondary, tint: .blue) {
                            githubAuth.deviceFlowState = .idle
                            githubAuth.startDeviceFlow()
                        } label: {
                            Text(preferences.tr("Đăng nhập thêm", "Add Another"))
                        }
                    }

                case .failed(let reason):
                    VStack(alignment: .leading, spacing: 8) {
                        Text(reason)
                            .font(.system(size: 12.5))
                            .foregroundColor(.orange)
                        IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true, compact: true) {
                            githubAuth.startDeviceFlow()
                        } label: {
                            Text(preferences.tr("Thử lại Device Flow", "Retry Device Flow"))
                        }
                    }
                }

                DisclosureGroup(
                    preferences.tr("OAuth Client ID riêng (Tùy chọn)", "Custom OAuth Client ID (Optional)"),
                    isExpanded: $showCustomOAuthConfig
                ) {
                    TextField("Iv1... hoặc client_id GitHub OAuth App", text: $githubAuth.customOAuthClientID)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                }
                .font(.system(size: 12.5))
            } header: {
                Text(preferences.tr("Đăng nhập Nhanh (OAuth Device Flow)", "Quick Browser Login (OAuth Device Flow)"))
            } footer: {
                Text(preferences.tr(
                    "Hoạt động 100% với mọi chứng chỉ .p12 / TrollStore, không phụ thuộc redirect URI hệ thống.",
                    "Works reliably under any .p12 / TrollStore signing profile without system redirect URI restrictions."
                ))
            }

            Section {
                SecureField("ghp_... hoặc github_pat_...", text: $patInput)
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)

                HStack(spacing: 8) {
                    IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true, compact: true) {
                        let candidate = patInput
                        Task { @MainActor () -> Void in
                            let ok = await githubAuth.signInWithToken(candidate, authKind: "pat")
                            if ok {
                                patInput = ""
                            }
                        }
                    } label: {
                        if githubAuth.isAuthenticating {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.75)
                                Text(preferences.tr("Đang kiểm tra...", "Verifying..."))
                            }
                        } else {
                            HStack(spacing: 5) {
                                Image(systemName: "key.fill")
                                Text(preferences.tr("Đăng nhập Token", "Sign In Token"))
                            }
                        }
                    }
                    .disabled(githubAuth.isAuthenticating || patInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    IDEActionButton(prominence: .secondary, tint: .blue, fullWidth: true, compact: true) {
                        if let createTokenURL = URL(string: "https://github.com/settings/tokens/new?description=Cityiscoding%20Mobile%20IDE&scopes=repo,read:org,user:email,workflow,gist") {
                            safariTarget = GitHubSafariURLItem(url: createTokenURL)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "safari")
                            Text(preferences.tr("Tạo Token 1-Chạm", "Create Token"))
                        }
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text("Personal Access Token (Classic & Fine-grained)")
            } footer: {
                Text(preferences.tr(
                    "Token được mã hóa an toàn trong iOS Keychain. Chọn đủ quyền 'repo' (Classic) hoặc 'Contents: Read & Write' (Fine-grained) để Clone & Push Private Repo.",
                    "Tokens are stored securely in iOS Keychain. Grant 'repo' (Classic) or 'Contents: Read & Write' (Fine-grained) for full Private Repo Clone & Push."
                ))
            }
        }
    }

    // MARK: - Tab 1: Paginated Private/Public Repo Browser + Branch Clone
    private var filteredRepos: [GitHubRepoItem] {
        let baseList: [GitHubRepoItem] = (repoFilter == .starred) ? githubAuth.starredRepositories : githubAuth.repositories
        let query = repoSearchText.trimmingCharacters(in: .whitespacesAndNewlines)

        return baseList.filter { item in
            switch repoFilter {
            case .all, .starred:
                break
            case .privateOnly:
                if !item.isPrivate { return false }
            case .publicOnly:
                if item.isPrivate { return false }
            case .orgOnly:
                if !item.isOrganizationRepo { return false }
            }

            if query.isEmpty { return true }
            return item.fullName.localizedCaseInsensitiveContains(query)
                || item.description.localizedCaseInsensitiveContains(query)
                || item.language.localizedCaseInsensitiveContains(query)
        }
    }

    private var repositoriesTabView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField(
                            preferences.tr("Tìm repo theo tên, ngôn ngữ...", "Search repos by name, language..."),
                            text: $repoSearchText
                        )
                        .font(.system(size: 13))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)

                        if !repoSearchText.isEmpty {
                            Button {
                                repoSearchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .cornerRadius(8)

                    if githubAuth.isSignedIn {
                        IDEPillButton(prominence: .secondary, tint: .blue) {
                            Task { @MainActor () -> Void in
                                await githubAuth.refreshRepositories(reset: true)
                            }
                        } label: {
                            if githubAuth.isLoadingRepos {
                                ProgressView().scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13.5, weight: .semibold))
                            }
                        }
                        .disabled(githubAuth.isLoadingRepos)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(GitHubRepoFilterMode.allCases) { mode in
                            Button {
                                repoFilter = mode
                            } label: {
                                HStack(spacing: 4.5) {
                                    Image(systemName: mode.systemImage)
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(mode.title(using: preferences))
                                        .font(.system(size: 11.5, weight: repoFilter == mode ? .bold : .medium))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5.5)
                                .background(repoFilter == mode ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground))
                                .foregroundColor(repoFilter == mode ? .white : .primary)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let clone = gitService.cloneStatus {
                    CloneStatusCard(status: clone) {
                        gitService.cloneStatus = nil
                        gitService.statusBanner = ""
                    }
                } else if !gitService.statusBanner.isEmpty {
                    Text(gitService.statusBanner)
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)

            List {
                if !githubAuth.isSignedIn {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(preferences.tr(
                                "Kết nối Tài khoản GitHub để tự động tải toàn bộ Private & Public Repositories của bạn.",
                                "Connect your GitHub Account to automatically list all of your Private & Public Repositories."
                            ))
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)

                            IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                                selectedTab = 0
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "person.crop.circle.badge.checkmark")
                                    Text(preferences.tr("Kết nối Tài khoản GitHub Ngay", "Connect GitHub Account"))
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(preferences.tr("Clone Nhanh Theo Link / Tên Repo", "Quick Clone by URL / owner/repo")) {
                    HStack(spacing: 8) {
                        TextField("owner/repo hoặc https://github.com/...", text: $quickCloneInput)
                            .font(.system(size: 12.5, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)

                        IDEPillButton(prominence: .prominent, tint: .blue) {
                            let target = quickCloneInput
                            cloningRepoName = target
                            Task { @MainActor () -> Void in
                                let dest = AlpineRuntimeService.shared.gitCloneParentDirectory
                                if let cloned = await gitService.cloneGitHubRepository(repoInput: target, into: dest) {
                                    workspace.switchWorkspaceFolder(to: cloned)
                                    liveServer.updateRootDirectory(cloned)
                                    dismiss()
                                }
                                cloningRepoName = nil
                            }
                        } label: {
                            Text(preferences.tr("Clone", "Clone"))
                                .font(.system(size: 12.5, weight: .bold))
                        }
                        .disabled(gitService.isBusy || quickCloneInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if githubAuth.isSignedIn {
                    Section(preferences.tr("Danh sách Kho Repo (\(filteredRepos.count))", "Repositories (\(filteredRepos.count))")) {
                        if githubAuth.isLoadingRepos && filteredRepos.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(preferences.tr("Đang tải toàn bộ repo từ GitHub...", "Loading repositories from GitHub..."))
                                    .font(.system(size: 13))
                                    .foregroundColor(.secondary)
                            }
                        } else if filteredRepos.isEmpty {
                            Text(preferences.tr("Không có repository nào khớp bộ lọc.", "No matching repositories found."))
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(filteredRepos) { repo in
                                repoRowView(repo)
                            }

                            if repoFilter != .starred && githubAuth.hasMoreRepoPages {
                                IDEActionButton(prominence: .secondary, tint: .blue, fullWidth: true, compact: true) {
                                    Task { @MainActor () -> Void in
                                        await githubAuth.refreshRepositories(reset: false)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        if githubAuth.isLoadingRepos {
                                            ProgressView().scaleEffect(0.75)
                                        }
                                        Text(preferences.tr("Tải thêm Repository...", "Load More Repositories..."))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func repoRowView(_ repo: GitHubRepoItem) -> some View {
        let selectedBranch = selectedBranchMap[repo.fullName] ?? repo.defaultBranch
        let branches = repoBranchesMap[repo.fullName] ?? [repo.defaultBranch]
        let isCloningThis = (cloningRepoName == repo.fullName && gitService.isBusy)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: repo.isPrivate ? "lock.fill" : "globe")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(repo.isPrivate ? .orange : .blue)

                Text(repo.fullName)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Spacer()

                if repo.isPrivate {
                    Text("Private")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16))
                        .foregroundColor(.orange)
                        .cornerRadius(4)
                }
            }

            if !repo.description.isEmpty {
                Text(repo.description)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                if !repo.language.isEmpty {
                    Text(repo.language)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if repo.stargazersCount > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.yellow)
                        Text("\(repo.stargazersCount)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer(minLength: 4)

                Menu {
                    ForEach(branches, id: \.self) { branch in
                        Button {
                            selectedBranchMap[repo.fullName] = branch
                        } label: {
                            if branch == selectedBranch {
                                Label(branch, systemImage: "checkmark")
                            } else {
                                Text(branch)
                            }
                        }
                    }
                    Divider()
                    Button {
                        loadingBranchesFor = repo.fullName
                        Task { @MainActor () -> Void in
                            let fetched = await githubAuth.fetchBranches(owner: repo.ownerLogin, repo: repo.name)
                            if !fetched.isEmpty {
                                repoBranchesMap[repo.fullName] = fetched
                            }
                            loadingBranchesFor = nil
                        }
                    } label: {
                        Label(preferences.tr("Tải tất cả nhánh", "Load All Branches"), systemImage: "arrow.clockwise")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10.5))
                        if loadingBranchesFor == repo.fullName {
                            ProgressView().scaleEffect(0.6)
                        } else {
                            Text(selectedBranch)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.secondary.opacity(0.22), lineWidth: 0.6)
                    )
                    .cornerRadius(6)
                }
                .buttonStyle(.borderless)

                IDEPillButton(prominence: .prominent, tint: .blue) {
                    cloningRepoName = repo.fullName
                    Task { @MainActor () -> Void in
                        let dest = AlpineRuntimeService.shared.gitCloneParentDirectory
                        if let cloned = await gitService.cloneGitHubRepository(
                            repoInput: repo.fullName,
                            into: dest,
                            branchOverride: selectedBranch
                        ) {
                            workspace.switchWorkspaceFolder(to: cloned)
                            liveServer.updateRootDirectory(cloned)
                            dismiss()
                        }
                        cloningRepoName = nil
                    }
                } label: {
                    if isCloningThis {
                        HStack(spacing: 4) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.7)
                            Text("Clone...")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: "icloud.and.arrow.down")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(preferences.tr("Clone & Mở", "Clone & Open"))
                                .font(.system(size: 11.5, weight: .bold))
                        }
                    }
                }
                .layoutPriority(2)
                .disabled(gitService.isBusy)
            }
        }
        .padding(.vertical, 4)
    }

    /// A repository of the signed-in account with the name typed (from the loaded list; GitHub ignores case).
    private var publishNameTaken: String? {
        let typed = publishRepoName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty else { return nil }
        let login = (githubAuth.activeAccount?.login ?? "").lowercased()
        return githubAuth.repositories.first { $0.name.lowercased() == typed && $0.ownerLogin.lowercased() == login }?.fullName
    }

    /// The GitHub repository the open folder is already a clone of, if any.
    private var existingRemoteSlug: String? {
        let vm = VMGitService.shared
        let vmRemote = vm.snapshotRoot?.standardizedFileURL == workspace.rootURL.standardizedFileURL ? vm.snapshot.githubSlug : nil
        return vmRemote ?? (gitService.remoteOriginURL.contains("github.com") ? gitService.remoteOriginURL : nil)
    }

    private var publishGuide: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(preferences.tr("Chức năng này làm gì?", "What does this do?")).font(.system(size: 12, weight: .bold))
            Text(preferences.tr(
                "Tạo một repository MỚI trên tài khoản GitHub đang đăng nhập rồi đẩy toàn bộ thư mục đang mở (workspace) lên đó. Dùng khi dự án chưa có trên GitHub: dự án viết mới trên iPhone, thư mục tải về, hoặc muốn tách một bản riêng của repo đã clone.",
                "Creates a NEW repository on the signed-in GitHub account and pushes the whole open folder to it. Use it when the project is not on GitHub yet: written on the iPhone, downloaded, or a separate copy of a clone."
            ))
            Text(preferences.tr("Các bước", "Steps")).font(.system(size: 12, weight: .bold)).padding(.top, 2)
            Text(preferences.tr(
                "1. Mở đúng thư mục dự án (tên hiện ở “Workspace hiện tại”).\n2. Nhập tên repo chưa có trên tài khoản (chữ, số, - _ .). Tên tự điền là tên thư mục — nếu đó là repo vừa clone thì tên đã tồn tại, hãy đổi tên.\n3. Thêm mô tả nếu muốn, chọn Private (chỉ bạn xem) hoặc Public.\n4. Bấm “Tạo Repo & Push Toàn Bộ Code”. Khi máy ảo terminal đang chạy, git trong máy ảo đẩy cả lịch sử commit; nếu không, app tải từng tệp qua GitHub API (chậm, bỏ qua tệp > 2 MB, chỉ hợp với dự án nhỏ).\n5. Xong: bấm “Mở Repo vừa tạo trên GitHub”. Các lần sau dùng tab Git (Commit & Push), không bấm lại nút này.",
                "1. Open the project folder (shown as “Active Workspace”).\n2. Type a name the account does not have yet (letters, digits, - _ .). The suggested name is the folder's; for a fresh clone it already exists, so change it.\n3. Optionally add a description; choose Private or Public.\n4. Tap “Create Repo & Push Workspace”. With the terminal VM running, git in the VM pushes the whole history; otherwise the app uploads file by file through the GitHub API (slow, skips files over 2 MB, for small projects only).\n5. Done: open the new repository. Later changes go through the Git tab (Commit & Push), not this button."
            ))
            Text(preferences.tr(
                "Không dùng chức năng này để đẩy thay đổi vào repo đã có — việc đó là Commit & Push ở tab Git. Thư mục bị bỏ qua khi tải qua API: .git, node_modules, .build, bộ nhớ đệm của công cụ.",
                "Do not use this to push changes to an existing repository — that is Commit & Push in the Git tab. Skipped by the API upload: .git, node_modules, .build, tool caches."
            ))
            .foregroundColor(.orange)
        }
        .font(.system(size: 11.5))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 4)
    }

    // MARK: - Tab 2: Publish Workspace & Quick Pull Request
    private var publishAndPRTabView: some View {
        Form {
            Section {
                if !githubAuth.isSignedIn {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(preferences.tr(
                            "Vui lòng kết nối Tài khoản GitHub trước khi tạo Repository hoặc Pull Request.",
                            "Connect your GitHub Account before publishing a workspace or creating a Pull Request."
                        ))
                        .font(.system(size: 12.5))
                        .foregroundColor(.orange)

                        IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                            selectedTab = 0
                        } label: {
                            Text(preferences.tr("Đi tới Đăng nhập GitHub", "Go to GitHub Sign In"))
                        }
                    }
                } else {
                    HStack {
                        Text(preferences.tr("Workspace hiện tại", "Active Workspace"))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(workspace.workspaceDisplayName)
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                    }

                    TextField(
                        preferences.tr("Tên Repository mới (vd: my-app)", "New repository name"),
                        text: $publishRepoName
                    )
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)

                    TextField(
                        preferences.tr("Mô tả ngắn (tùy chọn)", "Short description (optional)"),
                        text: $publishDescription
                    )
                    .font(.system(size: 13))

                    Toggle(isOn: $publishIsPrivate) {
                        HStack(spacing: 6) {
                            Image(systemName: publishIsPrivate ? "lock.fill" : "globe")
                                .foregroundColor(publishIsPrivate ? .orange : .blue)
                            Text(preferences.tr("Private Repository (Chỉ mình bạn xem)", "Private Repository"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }

                    IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                        workspace.saveAllTabs()
                        let name = publishRepoName
                        let desc = publishDescription
                        let isPriv = publishIsPrivate
                        Task { @MainActor () -> Void in
                            let ok = await gitService.publishWorkspaceToNewRepo(
                                name: name,
                                description: desc,
                                isPrivate: isPriv,
                                workspaceRoot: workspace.rootURL
                            )
                            if ok {
                                workspace.resetDiffBaselineToCurrentDisk(with: gitService.commits.first?.snapshotFiles)
                                let rawURL = gitService.remoteOriginURL
                                publishedRepoURLString = rawURL.hasSuffix(".git") ? String(rawURL.dropLast(4)) : rawURL
                            }
                        }
                    } label: {
                        if gitService.isBusy {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.8)
                                Text(preferences.tr("Đang tạo Repo & Push Code...", "Creating Repo & Pushing..."))
                            }
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.to.line")
                                Text(preferences.tr("Tạo Repo & Push Toàn Bộ Code", "Create Repo & Push Workspace"))
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .disabled(gitService.isBusy || publishRepoName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || publishNameTaken != nil)

                    if let taken = publishNameTaken {
                        Text(preferences.tr(
                            "Tài khoản đã có repo “\(taken)”. Đặt tên khác để tạo repo mới; muốn đẩy vào repo đó thì dùng tab Git › Commit & Push.",
                            "The account already has “\(taken)”. Choose another name for a new repository, or push to it from the Git tab."
                        ))
                        .font(.system(size: 11.5))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if let existing = existingRemoteSlug {
                        Text(preferences.tr(
                            "Thư mục này đang nối với \(existing). Tạo repo mới sẽ đẩy code sang repo mới; địa chỉ cũ được giữ với tên “upstream”.",
                            "This folder is linked to \(existing). A new repository receives the code; the old address stays as “upstream”."
                        ))
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    if let repoLink = publishedRepoURLString, let url = URL(string: repoLink) {
                        IDEActionButton(prominence: .secondary, tint: .blue, fullWidth: true, compact: true) {
                            safariTarget = GitHubSafariURLItem(url: url)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "safari")
                                Text(preferences.tr("Mở Repo vừa tạo trên GitHub", "Open Repository on GitHub"))
                            }
                        }
                    }
                }
            } header: {
                Text(preferences.tr("Đưa Dự Án Lên GitHub (Publish)", "Publish Local Workspace to GitHub"))
            } footer: {
                if githubAuth.isSignedIn { publishGuide }
            }

            if !gitService.remoteOriginURL.isEmpty {
                Section {
                    HStack {
                        Text("Remote")
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(gitService.remoteOriginURL)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    TextField(preferences.tr("Tiêu đề Pull Request...", "Pull Request title..."), text: $prTitleInput)
                        .font(.system(size: 13))

                    TextField(preferences.tr("Nhánh đích (Base branch, vd: main)", "Base branch (e.g. main)"), text: $prBaseBranch)
                        .font(.system(size: 12.5, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)

                    TextField(preferences.tr("Mô tả thay đổi...", "Description..."), text: $prBodyInput)
                        .font(.system(size: 12.5))

                    IDEActionButton(prominence: .prominent, tint: .blue, fullWidth: true) {
                        let title = prTitleInput
                        let body = prBodyInput
                        let base = prBaseBranch
                        Task { @MainActor () -> Void in
                            if let prURL = await gitService.createPullRequest(
                                title: title,
                                body: body,
                                head: gitService.currentBranch,
                                base: base
                            ) {
                                createdPRURLString = prURL
                                prTitleInput = ""
                                prBodyInput = ""
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                            Text(preferences.tr("Tạo Pull Request (\(gitService.currentBranch) -> \(prBaseBranch))", "Create Pull Request"))
                        }
                    }
                    .padding(.vertical, 2)
                    .disabled(gitService.isBusy || !githubAuth.isSignedIn || prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let prLink = createdPRURLString, let url = URL(string: prLink) {
                        IDEActionButton(prominence: .secondary, tint: .blue, fullWidth: true, compact: true) {
                            safariTarget = GitHubSafariURLItem(url: url)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "safari")
                                Text(preferences.tr("Xem Pull Request vừa tạo", "Open Created Pull Request"))
                            }
                        }
                    }
                } header: {
                    Text(preferences.tr("Tạo Pull Request Nhanh", "Quick Create Pull Request"))
                }
            }

            if !gitService.statusBanner.isEmpty {
                Section(preferences.tr("Trạng thái Git", "Git Status")) {
                    Text(gitService.statusBanner)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
        }
    }
}
