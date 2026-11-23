import SwiftUI
import UIKit

/// Claude with a Claude account: the official Claude Code CLI on the user's SSH host.
/// The user signs in on claude.ai and only pastes the code that page shows; the app never handles credentials.
struct ClaudeCodeSheet: View {
    @ObservedObject var sshService: SSHWorkspaceService
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = ClaudeCodeSSHService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0
    @State private var codeInput = ""
    @State private var prompt = ""
    @State private var confirmSync = false

    var body: some View {
        CompatibleNavigationContainer {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text(preferences.tr("Tài khoản", "Account")).tag(0)
                    Text(preferences.tr("Hội thoại", "Chat")).tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if tab == 0 {
                    accountForm
                } else {
                    chatView
                }
            }
            .navigationTitle("Claude Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
        }
        .task {
            service.noteIntent()
            if service.workingDirectory == "~",
               let bound = sshService.remoteDirectoryBound(to: workspace.rootURL) {
                service.workingDirectory = bound
            }
            if service.status == .unknown || service.status == .notConnected {
                await service.refreshStatus(ssh: sshService)
            }
            await service.installIfWanted(ssh: sshService)
            if case .ready = service.status { tab = 1 }
        }
        .onChange(of: service.loginPhase) { phase in
            if phase == .succeeded { tab = 1 }
        }
        .alert(preferences.tr("Đồng bộ lại dự án từ VPS?", "Re-sync project from the VPS?"), isPresented: $confirmSync) {
            Button(preferences.tr("Đồng bộ", "Sync"), role: .destructive) {
                Task { _ = await sshService.mountRemoteProjectDirectory(remotePath: service.workingDirectory, into: workspace) }
            }
            Button(preferences.tr("Huỷ", "Cancel"), role: .cancel) {}
        } message: {
            Text(preferences.tr(
                "Bản sao cục bộ của dự án sẽ được tải lại từ máy chủ; thay đổi chưa lưu trên máy sẽ mất.",
                "The local copy of the project is downloaded again from the host; unsaved local changes are lost."
            ))
        }
    }

    // MARK: Account

    private var accountForm: some View {
        Form {
            Section {
                statusRow
                if !sshService.isConnected {
                    Text(preferences.tr(
                        "Cần kết nối một máy chủ SSH (VPS hoặc máy tính của bạn) ở thanh bên → SSH. Claude Code chạy trên máy đó, không chạy trong Alpine của iPhone.",
                        "Connect an SSH host (your VPS or computer) from the sidebar → SSH. Claude Code runs there, not inside the iPhone's Alpine."
                    ))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                }
                HStack {
                    Button {
                        Task { await service.refreshStatus(ssh: sshService) }
                    } label: {
                        Label(preferences.tr("Kiểm tra lại", "Check again"), systemImage: "arrow.clockwise")
                    }
                    .disabled(service.status == .checking || !sshService.isConnected)
                    Spacer()
                    if case .ready = service.status {
                        Button(role: .destructive) {
                            Task { await service.logout(ssh: sshService) }
                        } label: {
                            Label(preferences.tr("Đăng xuất", "Sign out"), systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
                if service.isReady {
                    Toggle(preferences.tr("Dùng làm Agent AI (khung chat bên phải)", "Use as the AI agent (right-hand chat)"), isOn: $service.useAsAgent)
                }
                Toggle(preferences.tr("Tự cài Claude Code trên máy chủ khi cần", "Install Claude Code on the host automatically when needed"), isOn: $service.autoInstall)
            } header: {
                Text(preferences.tr("Trạng thái", "Status"))
            } footer: {
                Text(preferences.tr(
                    "App chỉ chuyển tiếp thao tác: bạn đăng nhập trên trang của Claude và dán mã xác thực vào đây, Claude Code chính thức trên máy chủ nhận mã đó. Thông tin đăng nhập chỉ nằm trên máy chủ của bạn; 3012 không đọc hay lưu chúng.",
                    "The app only relays input: you sign in on Claude's own page and paste the code here; the official Claude Code on your host receives it. Credentials stay on your host; 3012 never reads or stores them."
                ))
            }

            if case .notInstalled = service.status {
                Section {
                    Button {
                        Task { await service.install(ssh: sshService) }
                    } label: {
                        HStack {
                            Label(preferences.tr("Cài Claude Code trên máy chủ", "Install Claude Code on the host"), systemImage: "arrow.down.circle")
                            Spacer()
                            if service.isInstalling { ProgressView() }
                        }
                    }
                    .disabled(service.isInstalling)
                    if !service.installLog.isEmpty {
                        Text(service.installLog)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                } footer: {
                    Text(preferences.tr(
                        "Dùng trình cài đặt chính thức (curl -fsSL https://claude.ai/install.sh | bash), dự phòng bằng npm.",
                        "Uses the official installer (curl -fsSL https://claude.ai/install.sh | bash), with npm as a fallback."
                    ))
                }
            }

            if case .needsLogin = service.status {
                loginSection
            } else if service.loginPhase != .idle && service.loginPhase != .succeeded {
                loginSection
            }

            Section {
                HStack {
                    Text(preferences.tr("Thư mục làm việc", "Working directory"))
                    Spacer()
                    TextField("~", text: $service.workingDirectory)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 13, design: .monospaced))
                }
                HStack {
                    Text("Model")
                    Spacer()
                    TextField(preferences.tr("mặc định", "default"), text: $service.model)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 13, design: .monospaced))
                }
                Picker(preferences.tr("Quyền", "Permissions"), selection: $service.permissionMode) {
                    ForEach(ClaudeCodeSSHService.PermissionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle(preferences.tr("Cho phép chạy lệnh shell", "Allow shell commands"), isOn: $service.allowShell)
            } header: {
                Text(preferences.tr("Phiên làm việc", "Session"))
            } footer: {
                Text(preferences.tr(
                    "Claude làm việc trực tiếp trong thư mục này trên máy chủ. “Cho phép chạy lệnh shell” cho phép nó chạy lệnh (test, build…) mà không hỏi — chỉ bật với thư mục bạn tin tưởng. Model có thể để trống hoặc dùng sonnet / opus / haiku.",
                    "Claude works directly in this folder on the host. “Allow shell commands” lets it run commands (tests, builds…) without asking — enable only for folders you trust. Model can be empty or sonnet / opus / haiku."
                ))
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch service.status {
        case .unknown:
            Label(preferences.tr("Chưa kiểm tra", "Not checked"), systemImage: "questionmark.circle")
                .foregroundColor(.secondary)
        case .checking:
            HStack {
                ProgressView()
                Text(preferences.tr("Đang kiểm tra…", "Checking…"))
            }
        case .notConnected:
            Label(preferences.tr("Chưa kết nối SSH", "SSH not connected"), systemImage: "bolt.horizontal.circle")
                .foregroundColor(.orange)
        case .notInstalled:
            Label(preferences.tr("Máy chủ chưa cài Claude Code", "Claude Code is not installed on the host"), systemImage: "exclamationmark.triangle")
                .foregroundColor(.orange)
        case .needsLogin(let version):
            VStack(alignment: .leading, spacing: 2) {
                Label(preferences.tr("Chưa đăng nhập Claude", "Not signed in to Claude"), systemImage: "person.crop.circle.badge.exclamationmark")
                    .foregroundColor(.orange)
                if !version.isEmpty {
                    Text(version).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
        case .ready(let version, let account):
            VStack(alignment: .leading, spacing: 2) {
                Label(preferences.tr("Đã đăng nhập Claude", "Signed in to Claude"), systemImage: "checkmark.seal.fill")
                    .foregroundColor(.green)
                Text([account, version].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 2) {
                Label(preferences.tr("Không kiểm tra được", "Could not check"), systemImage: "xmark.octagon")
                    .foregroundColor(.red)
                Text(reason).font(.system(size: 11)).foregroundColor(.secondary)
            }
        }
    }

    private var loginSection: some View {
        Section {
            switch service.loginPhase {
            case .idle, .succeeded:
                Button {
                    codeInput = ""
                    Task { await service.beginLogin(ssh: sshService) }
                } label: {
                    Label(preferences.tr("Đăng nhập bằng tài khoản Claude", "Sign in with your Claude account"), systemImage: "person.badge.key")
                }
                .disabled(!sshService.isConnected)
            case .starting:
                HStack {
                    ProgressView()
                    Text(preferences.tr("Đang lấy liên kết đăng nhập từ máy chủ…", "Getting the sign-in link from the host…"))
                        .font(.system(size: 13))
                }
                cancelLoginButton
            case .waitingForCode:
                if let url = service.loginURL {
                    Button {
                        UIApplication.shared.open(url)
                    } label: {
                        Label(preferences.tr("1. Mở trang đăng nhập Claude", "1. Open the Claude sign-in page"), systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.string = url.absoluteString
                    } label: {
                        Label(preferences.tr("Sao chép liên kết", "Copy link"), systemImage: "doc.on.doc")
                            .font(.system(size: 12))
                    }
                }
                Text(preferences.tr(
                    "2. Đăng nhập, bấm cho phép, rồi sao chép mã Claude hiển thị và dán vào ô dưới.",
                    "2. Sign in, authorize, then copy the code Claude shows and paste it below."
                ))
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                TextField(preferences.tr("Dán mã xác thực", "Paste the authentication code"), text: $codeInput)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 13, design: .monospaced))
                Button {
                    let code = codeInput
                    codeInput = ""
                    Task { await service.submitLoginCode(code, ssh: sshService) }
                } label: {
                    Label(preferences.tr("3. Gửi mã", "3. Send code"), systemImage: "paperplane")
                }
                .disabled(codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                cancelLoginButton
            case .verifying:
                HStack {
                    ProgressView()
                    Text(preferences.tr("Đang xác nhận với Claude…", "Verifying with Claude…"))
                        .font(.system(size: 13))
                }
            case .failed(let reason):
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundColor(.red)
                Button {
                    codeInput = ""
                    Task { await service.beginLogin(ssh: sshService) }
                } label: {
                    Label(preferences.tr("Thử đăng nhập lại", "Try signing in again"), systemImage: "arrow.clockwise")
                }
            }
            if !service.loginMessage.isEmpty {
                Text(service.loginMessage)
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
            }
        } header: {
            Text(preferences.tr("Đăng nhập", "Sign in"))
        }
    }

    private var cancelLoginButton: some View {
        Button(role: .cancel) {
            Task { await service.cancelLogin(ssh: sshService) }
        } label: {
            Text(preferences.tr("Huỷ đăng nhập", "Cancel sign-in"))
        }
    }

    // MARK: Chat

    private var chatView: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if service.messages.isEmpty {
                            Text(preferences.tr(
                                "Giao việc cho Claude: mô tả thay đổi bạn muốn trong thư mục làm việc trên máy chủ. Lượt sau sẽ nối tiếp phiên này.",
                                "Give Claude a task: describe the change you want in the working directory on the host. Follow-ups continue this session."
                            ))
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .padding(.top, 8)
                        }
                        ForEach(service.messages) { message in
                            messageRow(message).id(message.id)
                        }
                        if service.isRunning {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text(preferences.tr("Claude đang làm việc…", "Claude is working…"))
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            .id("running")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .onChange(of: service.messages.count) { _ in
                    if let last = service.messages.last {
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }

            if !service.runNote.isEmpty || service.canResumeWatching || !service.changedRemoteFiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if !service.runNote.isEmpty {
                        Text(service.runNote).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    HStack(spacing: 12) {
                        if service.canResumeWatching {
                            Button(preferences.tr("Tiếp tục theo dõi", "Resume watching")) {
                                service.resumeWatching(ssh: sshService)
                            }
                            .font(.system(size: 12, weight: .semibold))
                        }
                        if !service.changedRemoteFiles.isEmpty,
                           let bound = sshService.remoteDirectoryBound(to: workspace.rootURL),
                           service.workingDirectory == bound || service.workingDirectory == "~" {
                            Button(preferences.tr("Đồng bộ lại dự án từ VPS", "Re-sync project from VPS")) {
                                confirmSync = true
                            }
                            .font(.system(size: 12, weight: .semibold))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $prompt)
                    .frame(minHeight: 38, maxHeight: 120)
                    .padding(4)
                    .background(Color(UIColor.secondarySystemBackground))
                    .cornerRadius(8)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(service.isRunning)
                if service.isRunning {
                    Button {
                        Task { await service.stop(ssh: sshService) }
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 26)).foregroundColor(.red)
                    }
                } else {
                    Button {
                        let text = prompt
                        prompt = ""
                        Task { await service.send(text, ssh: sshService) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
                    }
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isReady)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            HStack {
                if !isReady {
                    Text(preferences.tr("Cần đăng nhập ở tab Tài khoản.", "Sign in on the Account tab first."))
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                }
                Spacer()
                Button(preferences.tr("Phiên mới", "New session")) { service.newConversation() }
                    .font(.system(size: 12))
                    .disabled(service.isRunning || service.messages.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    private var isReady: Bool {
        if case .ready = service.status { return sshService.isConnected }
        return false
    }

    @ViewBuilder
    private func messageRow(_ message: ClaudeCodeMessage) -> some View {
        switch message.role {
        case .user:
            Text(message.text)
                .font(.system(size: 13))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.14))
                .cornerRadius(10)
                .textSelection(.enabled)
        case .assistant:
            Text(message.text)
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        case .tool:
            Text(message.text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .system:
            Text(message.text)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .error:
            Text(message.text)
                .font(.system(size: 12))
                .foregroundColor(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}
