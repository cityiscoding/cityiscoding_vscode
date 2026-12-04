import SwiftUI
import UIKit

/// "Account Claude mua gói" in the AI settings: one tap runs the **official** Claude Code sign-in
/// (`claude auth login`) in a terminal tab of the VM, starting the VM and installing Claude Code first when needed.
/// The sign-in page opens in Safari and the terminal bridges its callback; the screen turns green by itself when the
/// CLI reports success. The CLI keeps the credentials; the app never reads them.
struct ClaudeSubscriptionQuickSection: View {
    @ObservedObject private var claude = ClaudeCodeSSHService.vm
    @State private var note = ""
    @State private var showAdvanced = false

    var body: some View {
        Section {
            if claude.isInstalling, let line = claude.installLog.split(separator: "\n").last {
                HStack { ProgressView(); Text(String(line.prefix(200))).font(.footnote).foregroundColor(.secondary) }
            }
            if claude.isReady {
                Label("Đã đăng nhập" + (claude.loginKind.map { " · " + $0.title } ?? "")
                      + (claude.accountLabel.isEmpty ? "" : " · " + claude.accountLabel), systemImage: "checkmark.seal.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.green)
                Text("Agent “Claude Code · …” đã có trong danh sách cấu hình ở trên; chọn nó để chat bằng gói Claude của bạn (lệnh /, skill, bản đồ dự án đều dùng được).")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                loginRows
            }
            // The sheet and the observer sit on one row: on a Section they are copied to every row of it, the
            // copies compete to present and tapping did nothing.
            Button {
                showAdvanced = true
            } label: {
                Label("Kiểu đăng nhập khác (Console API, gateway)…", systemImage: "slider.horizontal.3")
            }
            .sheet(isPresented: $showAdvanced) { ClaudeVMLoginHost() }
            .onChange(of: claude.loginPhase) { phase in
                if phase == .succeeded { note = "Đăng nhập thành công." }
            }
        } header: {
            Text("Claude Code trong máy ảo (gói Pro / Max / Team)")
        } footer: {
            Text("Dùng Claude Code chính thức trong máy ảo terminal: lệnh claude auth login chạy trong tab Terminal, trang đăng nhập mở bằng Safari. App không đọc hay lưu thông tin đăng nhập.")
        }
    }

    @ViewBuilder
    private var loginRows: some View {
        Button {
            note = ""
            Task { await claude.signInInTerminal() }
        } label: {
            HStack {
                Label(claude.terminalLoginActive ? "Mở lại đăng nhập trong Terminal" : "Đăng nhập trong Terminal (mở Safari)",
                      systemImage: "terminal")
                if !claude.terminalLoginNote.isEmpty { Spacer(); ProgressView() }
            }
        }
        .disabled(claude.isInstalling)
        if !claude.terminalLoginNote.isEmpty {
            Text(claude.terminalLoginNote).font(.footnote).foregroundColor(.secondary)
        }
        if claude.terminalLoginActive {
            Button("Thôi theo dõi đăng nhập", role: .destructive) { claude.cancelTerminalLogin() }
        }
        if !note.isEmpty {
            Text(note).font(.footnote).foregroundColor(.secondary)
        }
        if !claude.loginMessage.isEmpty {
            Text(claude.loginMessage).font(.footnote).foregroundColor(.orange)
        }
    }
}

/// GitHub Copilot through the **official** Copilot CLI in the terminal VM (models include Grok, GPT, Claude, Gemini
/// depending on the plan). The CLI signs in with GitHub's device flow by itself; Cityiscoding opens the page and copies
/// the code. The GitHub account token is passed only when the CLI documents that token kind.
struct CopilotCLISection: View {
    @ObservedObject private var copilot = CopilotCLIService.shared
    @ObservedObject private var github = GitHubAccountService.shared
    @ObservedObject private var vmSSH = VMGuestSSH.shared
    @ObservedObject private var updater = AgentAutoUpdater.shared

    var body: some View {
        Section {
            AgentAccountRows(kind: .copilot)
            statusRow
            Picker("Gói Copilot đã mua", selection: $copilot.plan) {
                ForEach(CopilotCLIService.Plan.allCases) { Text($0.title).tag($0) }
            }
            if copilot.accountTokenKind != nil {
                Toggle("Dùng token tài khoản GitHub đã đăng nhập (\(copilot.accountTokenKind ?? ""))", isOn: $copilot.useAccountToken)
            } else if copilot.accountTokenUnsupported {
                Text("Token GitHub hiện tại là PAT cổ điển (ghp_), Copilot CLI không nhận loại này: đăng nhập bằng nút bên dưới.")
                    .font(.footnote)
                    .foregroundColor(.orange)
            }
            loginRows
            Button {
                Task { await copilot.fetchServerModels() }
            } label: {
                HStack {
                    Label("Lấy danh sách model từ GitHub", systemImage: "arrow.clockwise")
                    if copilot.fetchingModels { Spacer(); ProgressView() }
                }
            }
            .disabled(copilot.fetchingModels)
            if copilot.models.isEmpty {
                Text("Chưa có danh sách model từ GitHub: agent dùng model mặc định của tài khoản (“default”). Cityiscoding không tự đặt tên model.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                Text("Model GitHub cho tài khoản này: " + copilot.models.prefix(16).map { copilot.displayName(for: $0) }.joined(separator: ", "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            if !copilot.modelsMessage.isEmpty {
                Text(copilot.modelsMessage)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Button {
                AIAgentService.current?.upsertCopilotProfile(models: copilot.suggestedModels)
            } label: {
                Label("Thêm / cập nhật agent “GitHub Copilot”", systemImage: "plus.circle")
            }
            if !copilot.installLog.isEmpty {
                Text(String(copilot.installLog.suffix(600)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(8)
            }
        } header: {
            Text("GitHub Copilot (model theo tài khoản GitHub)")
        } footer: {
            Text("Chạy bản Copilot CLI chính thức (github/copilot-cli) trong máy ảo terminal. Trên Alpine, bản musl chính thức bị lỗi module native (Node-API), nên Cityiscoding cài bản glibc chính thức trong một Debian tối giản (chroot, ~28 MB) dùng chung /root (các dự án) với máy ảo. Đăng nhập bằng mã thiết bị của chính CLI: app mở trang GitHub, sao chép mã và tự trả lời câu hỏi của CLI, không cần gõ /login trong terminal. Máy ảo không có keychain nên CLI lưu token đăng nhập trong tệp ~/.copilot/config.json bên trong máy ảo (tuỳ chọn storeTokenPlaintext của CLI). Gói Copilot Free có model miễn phí giới hạn lượt. Chưa kiểm chứng trên máy.")
        }
        .task {
            if vmSSH.connected, copilot.status == .unknown { await copilot.refreshStatus() }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch copilot.status {
        case .installed(let version):
            Label("Copilot CLI \(version)" + (copilot.canAnswer ? " · sẵn sàng" : " · chưa đăng nhập"),
                  systemImage: copilot.canAnswer ? "checkmark.seal.fill" : "exclamationmark.circle")
                .foregroundColor(copilot.canAnswer ? .green : .orange)
            if let latest = updater.available[.copilot], latest.compare(version, options: .numeric) == .orderedDescending {
                Button(copilot.isInstalling ? "Đang cập nhật…" : "Cập nhật lên Copilot CLI \(latest)") {
                    Task { await copilot.install() }
                }
                .disabled(copilot.isInstalling || !vmSSH.connected)
            }
        case .notInstalled:
            Button(copilot.isInstalling ? "Đang cài Copilot CLI…" : "Cài Copilot CLI chính thức") {
                Task { await copilot.install() }
            }
            .disabled(copilot.isInstalling || !vmSSH.connected)
        case .checking:
            HStack { ProgressView(); Text("Đang kiểm tra…") }
        case .vmNotReady:
            Text("Máy ảo terminal chưa sẵn sàng.").foregroundColor(.secondary)
        case .failed(let message):
            Text(message).font(.footnote).foregroundColor(.orange)
            Button("Kiểm tra lại") { Task { await copilot.refreshStatus() } }
                .disabled(!vmSSH.connected)
            Button(copilot.isInstalling ? "Đang cài Copilot CLI…" : "Cài lại Copilot CLI chính thức") {
                Task { await copilot.install() }
            }
            .disabled(copilot.isInstalling || !vmSSH.connected)
        case .unknown:
            Button("Kiểm tra Copilot CLI") { Task { await copilot.refreshStatus() } }
                .disabled(!vmSSH.connected)
        }
    }

    @ViewBuilder
    private var loginRows: some View {
        if copilot.loggingIn {
            if !copilot.loginCode.isEmpty {
                HStack {
                    Text("Mã thiết bị:")
                    Text(copilot.loginCode).font(.system(size: 15, weight: .bold, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button("Sao chép") { UIPasteboard.general.string = copilot.loginCode }
                }
            }
            if let url = copilot.loginURL {
                Button {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                } label: {
                    Label("Mở trang GitHub để nhập mã", systemImage: "safari")
                }
            } else {
                HStack { ProgressView(); Text("Đang chờ Copilot CLI…").font(.footnote) }
            }
            Button("Huỷ", role: .destructive) { copilot.cancelLogin() }
        } else {
            Button {
                Task { await copilot.beginLogin() }
            } label: {
                Label(copilot.signedInByCLI ? "Đăng nhập lại GitHub Copilot" : "Đăng nhập GitHub Copilot (mã thiết bị)", systemImage: "person.badge.key")
            }
            .disabled(!vmSSH.connected || copilot.isInstalling)
        }
        if !copilot.loginMessage.isEmpty {
            Text(copilot.loginMessage).font(.footnote).foregroundColor(.secondary)
        }
    }
}

/// Skills (SKILL.md library, AutoSkill-style learning, autoskills) and the project map (native + graphify).
struct AgentKnowledgeSection: View {
    @ObservedObject private var skills = AgentSkillLibrary.shared
    @ObservedObject private var map = ProjectMapService.shared
    @State private var installing: String?
    @State private var message = ""

    var body: some View {
        Section {
            NavigationLink {
                AgentSkillsManager(aiService: AIAgentService.current)
            } label: {
                Label("Quản lý skill (\(skills.skills.count))", systemImage: "books.vertical")
            }
            Toggle("Tự chọn skill phù hợp cho mọi model", isOn: $skills.autoUse)
            Toggle("Tự cài skill chính thức cho stack dự án", isOn: $skills.autoInstall)
            Text(skillsSummary)
                .font(.footnote)
                .foregroundColor(.secondary)
            ForEach(skills.suggestions, id: \.id) { hit in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hit.skill)
                            .font(.system(size: 14, weight: .medium))
                        Text("\(hit.source) · \(hit.installs) lượt cài · gợi ý cho stack")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if installing == hit.id {
                        ProgressView()
                    } else {
                        Button("Cài") { install(hit) }
                            .buttonStyle(.bordered)
                            .disabled(installing != nil)
                    }
                }
            }
            if !message.isEmpty {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Toggle("Tự cài graphify, dựng & cập nhật đồ thị (máy ảo)", isOn: $map.autoGraphify)
            Text("Bản đồ dự án: \(map.fileCount) file" + (map.building ? " · đang quét…" : "") + (map.note.isEmpty ? "" : " · " + map.note) + " · /map, /graphify.")
                .font(.footnote)
                .foregroundColor(.secondary)
        } header: {
            Text("Skill & bản đồ dự án")
        } footer: {
            Text("Mỗi yêu cầu chỉ gửi mục lục skill, tối đa 3 skill khớp nhất (ưu tiên skill hợp stack dự án) và các file, symbol liên quan nhất kèm dòng trong đồ thị graphify, nên tiết kiệm token hơn gửi cả cây thư mục. Khi máy ảo đang chạy, đồ thị tự dựng lần đầu và tự cập nhật sau mỗi lần agent (Claude Code, Cursor, Copilot, model API) hoặc editor sửa code. Skill tự cài nằm ở .cityiscoding/auto-skills (git bỏ qua); skill dùng chung ở Tệp › Cityiscoding › root › .cityiscoding › skills, được nối vào thư mục của Claude Code, Codex, Copilot và Cursor trong máy ảo.")
        }
    }

    private var skillsSummary: String {
        var parts: [String] = ["\(skills.skills.count) skill"]
        if !skills.stack.isEmpty { parts.append("stack: " + skills.stack.joined(separator: ", ")) }
        if !skills.note.isEmpty { parts.append(skills.note) }
        parts.append("/skills, /find-skills, /learn.")
        return parts.joined(separator: " · ")
    }

    private func install(_ hit: SkillRegistry.Hit) {
        guard let root = skills.projectRoot else {
            message = "Mở một dự án trước."
            return
        }
        installing = hit.id
        message = ""
        Task {
            do {
                try await skills.installSuggestion(hit, projectRoot: root)
                message = "Đã cài \(hit.skill) cho dự án (Claude Code, Codex, Copilot, Cursor đều thấy)."
            } catch {
                message = error.localizedDescription
            }
            installing = nil
        }
    }
}

/// Opens Claude's sign-in link in the Claude app when the app is installed and accepts that link (universal link),
/// otherwise right away in Safari. Measured 2026-11-24 from claude.ai's apple-app-site-association: the Claude iOS
/// app (com.anthropic.claude) does not claim `/oauth/authorize?…` links (queries are excluded), so today this falls
/// back to Safari; if Anthropic adds the path, the app opens without any change here.
enum ClaudeLoginOpener {
    @MainActor
    static func open(_ url: URL, completion: ((Bool) -> Void)? = nil) {
        // A localhost callback has to come back through Safari (bridged to the VM); the Claude app cannot return it.
        if TerminalLoopbackBridge.callbackPort(in: url) != nil {
            UIApplication.shared.open(url, options: [:]) { _ in completion?(false) }
            return
        }
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { openedInApp in
            if openedInApp {
                completion?(true)
            } else {
                UIApplication.shared.open(url, options: [:]) { _ in completion?(false) }
            }
        }
    }
}

/// Cursor through the **official** Cursor CLI (`cursor-agent`) in the terminal VM: the user's own Cursor account,
/// signed in by the CLI on cursor.com, and the model list Cursor returns for that account.
struct CursorCLISection: View {
    @ObservedObject private var cursor = CursorCLIService.shared
    @ObservedObject private var updater = AgentAutoUpdater.shared

    /// The newer release the last check found, if it is not the installed one.
    private var newerVersion: String? {
        guard case .installed(let current) = cursor.status, let latest = updater.available[.cursor], latest != current else { return nil }
        return latest
    }

    var body: some View {
        Section {
            AgentAccountRows(kind: .cursor)
            HStack {
                switch cursor.status {
                case .installed(let version):
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Cursor CLI \(version) · \(cursor.signedIn ? "đã đăng nhập" : "chưa đăng nhập")", systemImage: cursor.signedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                            .foregroundColor(cursor.signedIn ? .green : .orange)
                        if cursor.signedIn, !cursor.accountEmail.isEmpty {
                            Text(cursor.accountEmail)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                case .notInstalled: Label("Chưa cài Cursor CLI", systemImage: "arrow.down.circle")
                case .vmNotReady: Label("Máy ảo terminal chưa sẵn sàng", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                case .checking: Label("Đang kiểm tra…", systemImage: "hourglass")
                case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundColor(.orange)
                case .unknown: Label("Chưa kiểm tra", systemImage: "questionmark.circle")
                }
                Spacer()
                if cursor.busy { ProgressView() }
            }
            if !cursor.isInstalled || newerVersion != nil {
                Button(newerVersion.map { "Cập nhật lên Cursor CLI \($0)" } ?? "Cài Cursor CLI chính thức") {
                    Task { await cursor.install() }
                }
                .disabled(cursor.busy)
            }
            if cursor.loggingIn {
                if let url = cursor.loginURL {
                    Button { UIApplication.shared.open(url) } label: { Label("Mở trang đăng nhập Cursor", systemImage: "safari") }
                }
                Button("Huỷ", role: .destructive) { cursor.cancelLogin() }
            } else {
                Button {
                    Task { await cursor.beginLogin() }
                } label: {
                    Label(cursor.signedIn ? "Đăng nhập lại tài khoản Cursor" : "Đăng nhập tài khoản Cursor", systemImage: "person.badge.key")
                }
                .disabled(cursor.busy)
            }
            if !cursor.loginMessage.isEmpty {
                Text(cursor.loginMessage).font(.footnote).foregroundColor(.secondary)
            }
            Button {
                Task { await cursor.fetchModels() }
            } label: {
                Label("Lấy danh sách model từ Cursor", systemImage: "arrow.clockwise")
            }
            .disabled(!cursor.isInstalled)
            if !cursor.models.isEmpty {
                Text("\(cursor.models.count) model cho tài khoản này" + (cursor.accountEmail.isEmpty ? "" : " · " + cursor.accountEmail) + (cursor.models.count <= 8 ? ": " + cursor.models.prefix(8).map { cursor.displayName(for: $0) }.joined(separator: ", ") : "."))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Button {
                AIAgentService.current?.upsertCursorProfile(models: cursor.suggestedModels)
            } label: {
                Label("Thêm / cập nhật agent “Cursor”", systemImage: "plus.circle")
            }
            if !cursor.log.isEmpty {
                Text(String(cursor.log.suffix(600)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(8)
            }
        } header: {
            Text("Cursor (CLI chính thức, tài khoản Cursor)")
        } footer: {
            Text("Chạy Cursor CLI chính thức (cursor-agent, cursor.com/cli) trong máy ảo terminal, bản glibc trong Debian tối giản. CLI tự đăng nhập trên cursor.com bằng tài khoản Cursor của bạn; lượt dùng/model theo gói Cursor của tài khoản. App chỉ đọc email/tên đăng nhập đã lưu (không đọc token). Agent chạy chế độ ask (chỉ đọc), sửa file qua khung duyệt của Cityiscoding. Không giả lập trình soạn thảo Cursor. Chưa kiểm chứng trên máy.")
        }
        .task { if VMGuestSSH.shared.isConnected, case .unknown = cursor.status { await cursor.refreshStatus() } }
    }
}

/// ChatGPT: signed in (official OpenAI Codex CLI, one or more ChatGPT accounts) or free without signing in
/// (OpenAI models through Pollinations, no account).
struct ChatGPTSection: View {
    @ObservedObject private var codex = CodexCLIService.shared
    @ObservedObject private var updater = AgentAutoUpdater.shared
    @State private var newModel = ""

    private var newerVersion: String? {
        guard case .installed(let current) = codex.status, let latest = updater.available[.codex],
              latest.compare(current, options: .numeric) == .orderedDescending else { return nil }
        return latest
    }

    var body: some View {
        Section {
            Button {
                AIAgentService.current?.activateChatGPTFree()
            } label: {
                Label("Dùng ChatGPT miễn phí (không đăng nhập)", systemImage: "gift")
            }
            AgentAccountRows(kind: .codex)
            HStack {
                switch codex.status {
                case .installed(let version):
                    Label("Codex CLI \(version) · \(codex.signedIn ? "đã đăng nhập" : "chưa đăng nhập")",
                          systemImage: codex.signedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                        .foregroundColor(codex.signedIn ? .green : .orange)
                case .notInstalled: Label("Chưa cài Codex CLI", systemImage: "arrow.down.circle")
                case .vmNotReady: Label("Máy ảo terminal chưa sẵn sàng", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                case .checking: Label("Đang kiểm tra…", systemImage: "hourglass")
                case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle").foregroundColor(.orange)
                case .unknown: Label("Chưa kiểm tra", systemImage: "questionmark.circle")
                }
                Spacer()
                if codex.isInstalling { ProgressView() }
            }
            if !codex.isInstalled || newerVersion != nil {
                Button(newerVersion.map { "Cập nhật lên Codex CLI \($0)" } ?? "Cài Codex CLI chính thức") {
                    Task { await codex.install() }
                }
                .disabled(codex.isInstalling)
            }
            if codex.loggingIn {
                if !codex.loginCode.isEmpty {
                    HStack {
                        Text(codex.loginCode).font(.system(size: 18, weight: .bold, design: .monospaced))
                        Spacer()
                        Button("Sao chép") { UIPasteboard.general.string = codex.loginCode }
                    }
                }
                if let url = codex.loginURL {
                    Button { UIApplication.shared.open(url) } label: { Label("Mở trang đăng nhập ChatGPT", systemImage: "safari") }
                }
                Button("Huỷ", role: .destructive) { codex.cancelLogin() }
            } else {
                Button {
                    Task { await codex.beginLogin() }
                } label: {
                    Label(codex.signedIn ? "Đăng nhập lại tài khoản ChatGPT (mã thiết bị)" : "Đăng nhập tài khoản ChatGPT (mã thiết bị)", systemImage: "person.badge.key")
                }
                .disabled(codex.isInstalling)
                Button {
                    Task { await codex.beginLogin(method: .browser) }
                } label: {
                    Label("Đăng nhập qua trình duyệt", systemImage: "safari")
                }
                .disabled(codex.isInstalling)
            }
            if !codex.loginMessage.isEmpty {
                Text(codex.loginMessage).font(.footnote).foregroundColor(.secondary)
            }
            HStack {
                TextField("Thêm model (vd. tên model Codex)", text: $newModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, design: .monospaced))
                Button("Thêm") {
                    let id = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !id.isEmpty, !codex.extraModels.contains(id) { codex.extraModels.append(id) }
                    newModel = ""
                }
                .disabled(newModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !codex.extraModels.isEmpty {
                ForEach(codex.extraModels, id: \.self) { id in
                    Text(id).font(.system(size: 12, design: .monospaced))
                }
                .onDelete { codex.extraModels.remove(atOffsets: $0) }
            }
            Button {
                AIAgentService.current?.upsertCodexProfile(models: codex.suggestedModels)
            } label: {
                Label("Thêm / cập nhật agent “ChatGPT”", systemImage: "plus.circle")
            }
            if !codex.installLog.isEmpty {
                Text(String(codex.installLog.suffix(600)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(8)
            }
        } header: {
            Text("ChatGPT (Codex CLI chính thức hoặc miễn phí)")
        } footer: {
            Text("Có đăng nhập: Codex CLI chính thức của OpenAI (github.com/openai/codex, bản musl tĩnh, kiểm SHA-256) chạy trong máy ảo terminal và tự đăng nhập bằng tài khoản ChatGPT của bạn (mã thiết bị; nếu tài khoản chưa bật “device code login” trong Cài đặt › Bảo mật của ChatGPT, Cityiscoding tự chuyển sang trang đăng nhập trình duyệt, chuyển tiếp localhost:1455 vào máy ảo). Mỗi tài khoản có CODEX_HOME riêng; app không đọc auth.json. Lượt dùng và model theo gói ChatGPT của tài khoản. Không đăng nhập: model OpenAI qua Pollinations (bên thứ ba, không phải tài khoản ChatGPT, giới hạn lượt, không tự chuyển sang nhà cung cấp trả phí). Chưa kiểm chứng trên máy.")
        }
        .task { if VMGuestSSH.shared.isConnected, case .unknown = codex.status { await codex.refreshStatus() } }
    }
}

/// What is installed, whether it is current, and one button to update everything now.
struct AgentUpdateSection: View {
    @ObservedObject private var updater = AgentAutoUpdater.shared

    var body: some View {
        Section {
            Toggle("Tự động cập nhật", isOn: $updater.enabled)
                .task { await updater.refreshInstalled() }
            ForEach(AgentAutoUpdater.Kind.allCases) { kind in
                row(kind, updater.items[kind] ?? AgentAutoUpdater.Item())
            }
            Button {
                Task { await updater.run(force: true) }
            } label: {
                Label(updater.running ? "Đang kiểm tra…" : "Kiểm tra và cập nhật ngay", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(updater.running)
        } header: {
            Text("Cập nhật Cursor, Copilot, Claude, ChatGPT, Agent free")
        } footer: {
            Text("Một công tắc cho mọi agent. Kiểm tra khi mở app, khi máy ảo vừa sẵn sàng và mỗi giờ khi app đang mở: model miễn phí mỗi 6 giờ, Cursor / Copilot / Claude Code / Codex và danh sách model mỗi ngày. Bản CLI mới chỉ tải khi có Wi-Fi, máy ảo đang chạy và agent không bận; bản đang chờ được cài ngay khi đủ điều kiện (bấm nút để cập nhật ngay trên mọi mạng).")
        }
    }

    private func row(_ kind: AgentAutoUpdater.Kind, _ item: AgentAutoUpdater.Item) -> some View {
        HStack(spacing: 10) {
            Image(systemName: kind.icon)
                .frame(width: 22)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.system(size: 13.5, weight: .semibold))
                Text(subtitle(item))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            badge(item.state)
        }
    }

    private func subtitle(_ item: AgentAutoUpdater.Item) -> String {
        var parts: [String] = []
        if case .waiting(let reason) = item.state { parts.append(reason) }
        if case .failed(let reason) = item.state { parts.append(reason) }
        if !item.detail.isEmpty { parts.append(item.detail) }
        if let at = item.checkedAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: "vi_VN")
            parts.append("kiểm tra " + formatter.localizedString(for: at, relativeTo: Date()))
        }
        return parts.isEmpty ? "Chưa kiểm tra" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func badge(_ state: AgentAutoUpdater.State) -> some View {
        switch state {
        case .checking, .updating:
            HStack(spacing: 4) {
                ProgressView().scaleEffect(0.7)
                Text(state == .updating ? "đang cài" : "đang xem").font(.system(size: 10))
            }
        case .upToDate:
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .waiting:
            Image(systemName: "clock.fill").foregroundColor(.orange)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
        case .notInstalled:
            Text("chưa cài").font(.system(size: 10)).foregroundColor(.secondary)
        case .idle:
            Image(systemName: "circle.dashed").foregroundColor(.secondary)
        }
    }
}
