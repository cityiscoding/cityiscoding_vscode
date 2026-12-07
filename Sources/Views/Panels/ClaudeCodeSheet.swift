import SwiftUI
import UIKit

/// Claude with a Claude account: the official Claude Code CLI on the user's SSH host.
/// The user signs in on claude.ai and only pastes the code that page shows; the app never handles credentials.
struct ClaudeCodeSheet: View {
    @ObservedObject var sshService: SSHWorkspaceService
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var preferences: EditorPreferences
    /// true: Claude Code inside the terminal VM; false: on the user's SSH server.
    let useVM: Bool
    @ObservedObject private var service: ClaudeCodeSSHService
    @ObservedObject private var vmSSH = VMGuestSSH.shared
    @Environment(\.dismiss) private var dismiss

    @State private var loginKind: ClaudeCodeSSHService.LoginKind = .subscription
    @State private var gatewayURL = ""
    @State private var gatewayToken = ""
    @State private var gatewayModel = ""
    @State private var gatewayNote = ""

    init(sshService: SSHWorkspaceService, workspace: WorkspaceManager, preferences: EditorPreferences, useVM: Bool? = nil) {
        self.sshService = sshService
        self.workspace = workspace
        self.preferences = preferences
        let vm = useVM ?? AlpineRuntimeService.shared.usesVM
        self.useVM = vm
        _service = ObservedObject(wrappedValue: vm ? ClaudeCodeSSHService.vm : ClaudeCodeSSHService.shared)
    }

    private var host: any ClaudeShellHost { useVM ? (VMGuestSSH.shared as any ClaudeShellHost) : (sshService as any ClaudeShellHost) }
    private var hostConnected: Bool { useVM ? vmSSH.connected : sshService.isConnected }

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
            if !useVM, service.workingDirectory == "~",
               let bound = sshService.remoteDirectoryBound(to: workspace.rootURL) {
                service.workingDirectory = bound
            }
            if useVM { _ = await AlpineRuntimeService.shared.prepare() }
            if service.status == .unknown || service.status == .notConnected {
                await service.refreshStatus(ssh: host)
            }
            await service.installIfWanted(ssh: host)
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
                if !hostConnected && useVM {
                    Text(preferences.tr("Máy ảo terminal chưa chạy hoặc chưa SSH được.", "The terminal VM is not running or not reachable over SSH."))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } else if !hostConnected {
                    Text(preferences.tr(
                        "Cần kết nối một máy chủ SSH (VPS hoặc máy tính của bạn) ở thanh bên → SSH. Claude Code chạy trên máy đó, không chạy trong Alpine của iPhone.",
                        "Connect an SSH host (your VPS or computer) from the sidebar → SSH. Claude Code runs there, not inside the iPhone's Alpine."
                    ))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                }
                HStack {
                    Button {
                        Task { await service.refreshStatus(ssh: host) }
                    } label: {
                        Label(preferences.tr("Kiểm tra lại", "Check again"), systemImage: "arrow.clockwise")
                    }
                    .disabled(service.status == .checking || !hostConnected)
                    Spacer()
                    if case .ready = service.status {
                        Button(role: .destructive) {
                            Task { await service.logout(ssh: host) }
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
                    "App chỉ chuyển tiếp thao tác: bạn đăng nhập trên trang của Claude và dán mã xác thực vào đây, Claude Code chính thức trên máy chủ nhận mã đó. Thông tin đăng nhập chỉ nằm trên máy chủ của bạn; Cityiscoding không đọc hay lưu chúng.",
                    "The app only relays input: you sign in on Claude's own page and paste the code here; the official Claude Code on your host receives it. Credentials stay on your host; Cityiscoding never reads or stores them."
                ))
            }

            if case .notInstalled = service.status {
                Section {
                    Button {
                        Task { await service.install(ssh: host) }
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
                if service.permissionMode == .acceptEdits {
                    Toggle(preferences.tr("Cho phép chạy lệnh shell", "Allow shell commands"), isOn: $service.allowShell)
                }
            } header: {
                Text(preferences.tr("Phiên làm việc", "Session"))
            } footer: {
                Text(preferences.tr(
                    "“Toàn quyền”: Claude sửa file, chạy mọi lệnh và đọc web mà không hỏi (mặc định trong máy ảo terminal, vốn là môi trường riêng của app). Claude làm việc trực tiếp trong thư mục này trên máy chủ. “Cho phép chạy lệnh shell” cho phép nó chạy lệnh (test, build…) mà không hỏi — chỉ bật với thư mục bạn tin tưởng. Model có thể để trống hoặc dùng sonnet / opus / haiku.",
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

    /// The VM's sign-in: `claude auth login` in a terminal tab, followed until the CLI reports the result.
    @ViewBuilder
    private var vmTerminalLoginRows: some View {
        Button {
            let kind = loginKind
            Task { await service.signInInTerminal(kind: kind, force: true) }
        } label: {
            HStack {
                Label(loginKind == .console
                      ? preferences.tr("Đăng nhập Anthropic Console trong Terminal", "Sign in with Anthropic Console in the Terminal")
                      : preferences.tr("Đăng nhập trong Terminal (mở Safari)", "Sign in in the Terminal (opens Safari)"),
                      systemImage: "terminal")
                if !service.terminalLoginNote.isEmpty { Spacer(); ProgressView() }
            }
        }
        .disabled(service.isInstalling)
        if !service.terminalLoginNote.isEmpty {
            Text(service.terminalLoginNote).font(.system(size: 12)).foregroundColor(.secondary)
        }
        if service.terminalLoginActive {
            Button(preferences.tr("Thôi theo dõi đăng nhập", "Stop following the sign-in"), role: .destructive) {
                service.cancelTerminalLogin()
            }
        }
    }

    private var loginSection: some View {
        Section {
            switch service.loginPhase {
            case .idle, .succeeded:
                Picker(preferences.tr("Kiểu đăng nhập", "Sign-in type"), selection: $loginKind) {
                    ForEach(ClaudeCodeSSHService.LoginKind.allCases) { Text($0.title).tag($0) }
                }
                if loginKind == .gateway {
                    TextField("ANTHROPIC_BASE_URL (https://…)", text: $gatewayURL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    SecureField("ANTHROPIC_AUTH_TOKEN", text: $gatewayToken)
                    TextField(preferences.tr("Model (tuỳ chọn)", "Model (optional)"), text: $gatewayModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button {
                        let url = gatewayURL, token = gatewayToken, model = gatewayModel
                        gatewayToken = ""
                        Task { gatewayNote = await service.configureGateway(baseURL: url, token: token, model: model, ssh: host) }
                    } label: {
                        Label(preferences.tr("Lưu vào cấu hình của Claude Code", "Save into Claude Code's settings"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(!hostConnected || gatewayURL.isEmpty || gatewayToken.isEmpty)
                    if !gatewayNote.isEmpty {
                        Text(gatewayNote).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                } else if useVM {
                    vmTerminalLoginRows
                } else {
                    // The terminal tab runs in the VM, not on this SSH host: here the CLI's link and code are relayed.
                    Button {
                        codeInput = ""
                        let kind = loginKind
                        Task { await service.beginLogin(kind: kind, ssh: host) }
                    } label: {
                        Label(loginKind == .console
                              ? preferences.tr("Đăng nhập Anthropic Console trên máy chủ SSH", "Sign in with Anthropic Console on the SSH host")
                              : preferences.tr("Lấy liên kết đăng nhập trên máy chủ SSH", "Get the sign-in link on the SSH host"),
                              systemImage: "person.badge.key")
                    }
                    .disabled(!hostConnected)
                }
                Text(useVM
                     ? preferences.tr("Lệnh claude auth login chạy trong tab Terminal của máy ảo, trang đăng nhập mở bằng Safari; màn hình tự chuyển khi CLI báo xong. App tự nhận diện kiểu đăng nhập và tạo agent tương ứng.",
                                      "claude auth login runs in a Terminal tab of the VM and opens the sign-in page in Safari; this screen updates when the CLI reports success. The app detects the sign-in type and creates the matching agent.")
                     : preferences.tr("Claude Code chính thức trên máy chủ SSH tự đăng nhập: Cityiscoding chỉ mở trang đăng nhập và chuyển mã bạn dán. Bạn cũng có thể chạy claude auth login trong một phiên SSH.",
                                      "The official Claude Code on the SSH host signs in by itself: Cityiscoding only opens the sign-in page and relays the code you paste. You can also run claude auth login in an SSH session."))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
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
                        ClaudeLoginOpener.open(url)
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
                    Task { await service.submitLoginCode(code, ssh: host) }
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
                    let kind = loginKind
                    Task { await service.beginLogin(kind: kind, ssh: host) }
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
            Task { await service.cancelLogin(ssh: host) }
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
                                service.resumeWatching(ssh: host)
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
                        Task { await service.stop(ssh: host) }
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 26)).foregroundColor(.red)
                    }
                } else {
                    Button {
                        let text = prompt
                        prompt = ""
                        Task { await service.send(text, ssh: host) }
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
        if case .ready = service.status { return hostConnected }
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

/// Compact sign-in screen for Claude Code in the terminal VM (opened from the AI provider settings).
/// The official CLI signs in by itself; this only starts it and relays the code the user pastes.
struct ClaudeVMLoginHost: View {
    @ObservedObject private var service = ClaudeCodeSSHService.vm
    @ObservedObject private var vmSSH = VMGuestSSH.shared
    @Environment(\.dismiss) private var dismiss
    @State private var kind: ClaudeCodeSSHService.LoginKind = .subscription
    @State private var gatewayURL = ""
    @State private var gatewayToken = ""
    @State private var gatewayModel = ""
    @State private var note = ""

    var body: some View {
        CompatibleNavigationContainer {
            Form {
                Section {
                    switch service.status {
                    case .ready(let version, let account):
                        Label("Đã đăng nhập" + (service.loginKind.map { " · " + $0.title } ?? ""), systemImage: "checkmark.seal.fill")
                            .foregroundColor(.green)
                        Text([account, version].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11)).foregroundColor(.secondary)
                    case .notInstalled:
                        Text("Claude Code chưa được cài trong máy ảo.")
                        Button(service.isInstalling ? "Đang cài…" : "Cài gói npm chính thức") {
                            Task { await service.install(ssh: VMGuestSSH.shared) }
                        }
                        .disabled(service.isInstalling || !vmSSH.connected)
                    case .checking:
                        HStack { ProgressView(); Text("Đang kiểm tra…") }
                    default:
                        Text(vmSSH.connected ? "Chưa đăng nhập." : "Máy ảo terminal chưa sẵn sàng.")
                    }
                    Button("Kiểm tra lại") { Task { await service.refreshStatus(ssh: VMGuestSSH.shared) } }
                        .disabled(!vmSSH.connected)
                } header: {
                    Text("Trạng thái")
                }

                Section {
                    Picker("Kiểu đăng nhập", selection: $kind) {
                        ForEach(ClaudeCodeSSHService.LoginKind.allCases) { Text($0.title).tag($0) }
                    }
                    if kind == .gateway {
                        TextField("ANTHROPIC_BASE_URL (https://…)", text: $gatewayURL)
                            .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
                        SecureField("ANTHROPIC_AUTH_TOKEN", text: $gatewayToken)
                        TextField("Model (tuỳ chọn)", text: $gatewayModel)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Lưu vào cấu hình của Claude Code") {
                            let url = gatewayURL, token = gatewayToken, model = gatewayModel
                            gatewayToken = ""
                            Task { note = await service.configureGateway(baseURL: url, token: token, model: model, ssh: VMGuestSSH.shared) }
                        }
                        .disabled(!vmSSH.connected || gatewayURL.isEmpty || gatewayToken.isEmpty)
                    } else {
                        loginButton
                        if !service.terminalLoginNote.isEmpty {
                            Text(service.terminalLoginNote).font(.system(size: 12)).foregroundColor(.secondary)
                        }
                        if service.terminalLoginActive {
                            Button("Thôi theo dõi đăng nhập", role: .destructive) { service.cancelTerminalLogin() }
                        }
                    }
                    if !note.isEmpty { Text(note).font(.system(size: 12)).foregroundColor(.secondary) }
                    if !service.loginMessage.isEmpty { Text(service.loginMessage).font(.system(size: 12)).foregroundColor(.orange) }
                } header: {
                    Text("Đăng nhập")
                } footer: {
                    Text("Lệnh claude auth login chạy trong tab Terminal, trang đăng nhập mở bằng Safari; màn hình tự chuyển khi CLI báo xong. Sau khi đăng nhập, agent “Claude Code · <kiểu đăng nhập>” được tạo tự động.")
                }
            }
            .navigationTitle("Claude Code (máy ảo)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
            .task {
                if await AlpineRuntimeService.shared.prepare() {
                    await service.refreshStatus(ssh: VMGuestSSH.shared)
                }
            }
        }
    }

    private var loginButton: some View {
        Button {
            let selected = kind
            Task { await service.signInInTerminal(kind: selected, force: true) }
        } label: {
            HStack {
                Label(kind == .console ? "Đăng nhập Anthropic Console trong Terminal" : "Đăng nhập trong Terminal (mở Safari)",
                      systemImage: "terminal")
                if !service.terminalLoginNote.isEmpty { Spacer(); ProgressView() }
            }
        }
        .disabled(service.isInstalling)
    }
}
