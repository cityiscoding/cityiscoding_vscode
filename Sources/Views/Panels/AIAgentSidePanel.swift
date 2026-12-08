import SwiftUI
import UIKit

public struct AIAgentSidePanel: View {
    @ObservedObject var aiService: AIAgentService
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var runner: CodeRunnerService
    @ObservedObject var preferences: EditorPreferences
    var intelligence: CodeIntelligenceService?
    var gitService: GitService?
    /// Needed to talk to Claude Code on the user's SSH host when the Claude account is the active agent.
    var sshService: SSHWorkspaceService?
    var onClose: () -> Void
    /// Opens the "Claude Code (Claude account)" sheet; the menu entry is hidden when nil.
    var onOpenClaudeAccount: (() -> Void)?

    @ObservedObject private var claudeSSH = ClaudeCodeSSHService.shared
    @ObservedObject private var claudeVM = ClaudeCodeSSHService.vm
    @ObservedObject private var vmSSH = VMGuestSSH.shared

    /// Claude Code in the terminal VM is the agent when its agent entry (format `.claudeCode`) is selected or the
    /// user switched it on in the Claude Code screen.
    private var claudeVMActive: Bool {
        // The VM running is enough: its SSH link drops for a moment under load and reconnects on the next command;
        // tying this to the link swapped the whole chat view back and forth.
        claudeVM.isReady && (vmSSH.connected || VirtualMachineService.shared.isPrimaryRunning)
            && (aiService.activeProfile?.format == .claudeCode || claudeVM.useAsAgent)
    }

    /// The Claude Code instance the panel talks to (VM first, then the user's SSH server).
    private var claude: ClaudeCodeSSHService { claudeVMActive || (claudeVM.isReady && !claudeSSH.isReady) ? claudeVM : claudeSSH }

    private var claudeHost: (any ClaudeShellHost)? {
        if claudeVMActive { return VMGuestSSH.shared }
        if let sshService, claudeSSH.useAsAgent, claudeSSH.isReady { return sshService }
        return nil
    }

    @State private var promptInput: String = ""
    @State private var pendingImages: [AIAttachmentImage] = []
    @State private var attachmentNotice: String? = nil
    @State private var showConfigSheet: Bool = false
    @State private var showModelPicker: Bool = false
    @State private var showSkillCreatorSheet: Bool = false
    /// Highlighted row of the `/` or `@` list (▲▼ / arrow keys, ↵ picks it).
    @State private var triggerSelection: Int = 0
    @State private var lastPromptInput: String = ""
    /// The chat scrolls along with new content only while the reader is at the bottom.
    @State private var followingChat = true
    @State private var chatScroll = ChatScrollBox()
    @State private var showRunDetails = false
    @State private var showBrowser = false
    @ObservedObject private var browser = AgentBrowser.shared
    @ObservedObject private var skillLibrary = AgentSkillLibrary.shared
    @ObservedObject private var copilot = CopilotCLIService.shared
    @ObservedObject private var ruleLibrary = AgentRuleLibrary.shared
    @State private var showRules = false
    @State private var showAccounts = false
    /// "Claude (sign in)" was picked while Claude Code is not signed in: the card is shown in the chat.
    @State private var showClaudeSignIn = false
    @ObservedObject private var accounts = AgentAccountService.shared

    /// Cityiscoding's agent colour (assistant header, command names).
    private static let agentTint = Color(hex: "#B07CFF")

    public init(
        aiService: AIAgentService,
        workspace: WorkspaceManager,
        runner: CodeRunnerService,
        preferences: EditorPreferences,
        intelligence: CodeIntelligenceService? = nil,
        gitService: GitService? = nil,
        sshService: SSHWorkspaceService? = nil,
        onOpenClaudeAccount: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.aiService = aiService
        self.workspace = workspace
        self.runner = runner
        self.preferences = preferences
        self.intelligence = intelligence
        self.gitService = gitService
        self.sshService = sshService
        self.onOpenClaudeAccount = onOpenClaudeAccount
        self.onClose = onClose
    }

    private enum TriggerMatch {
        case slash(query: String, tokenRange: Range<String.Index>)
        case mention(query: String, tokenRange: Range<String.Index>)
    }

    private var activeTrigger: TriggerMatch? { trigger(for: promptInput) }

    private func trigger(for s: String) -> TriggerMatch? {
        guard !s.isEmpty else { return nil }
        let start = s.lastIndex(where: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .map { s.index(after: $0) } ?? s.startIndex
        let token = String(s[start..<s.endIndex])
        if token.hasPrefix("/") {
            return .slash(query: String(token.dropFirst()).lowercased(), tokenRange: start..<s.endIndex)
        }
        if token.hasPrefix("@") {
            return .mention(query: String(token.dropFirst()).lowercased(), tokenRange: start..<s.endIndex)
        }
        return nil
    }

    /// True while prompts go to Claude Code on the user's SSH host (signed-in Claude account) instead of an API provider.
    private var claudeActive: Bool {
        claudeVMActive || (claudeSSH.useAsAgent && claudeSSH.isReady && sshService != nil)
    }

    private var commandContext: AgentCommandContext {
        AgentCommandContext(aiService: aiService, workspace: workspace, claude: claude, claudeHost: claudeHost,
                            claudeActive: claudeActive, tr: { preferences.tr($0, $1) }, openClaudeAccount: onOpenClaudeAccount)
    }

    /// Rows of the `/` list for the active agent (Claude Code's commands when it is the agent, else the app's,
    /// the provider's and every skill).
    private func slashItems(query: String) -> [AgentCommand] {
        let agent: AgentCommandCatalog.Agent = claudeActive
            ? .claudeCode
            : .api(format: aiService.activeProfile?.format ?? .openAICompatible, baseURL: aiService.activeProfile?.baseURL ?? "",
                   model: aiService.activeProfile?.resolvedModelID ?? "")
        let all = AgentCommandCatalog.commands(for: agent, skills: aiService.allSkills, library: skillLibrary.skills,
                                               tr: { preferences.tr($0, $1) })
        return AgentCommandCatalog.filter(all, query: query)
    }

    /// Rows of the `@` list: context keywords, older chats (`@chat:`), then files.
    private func mentionItems(query: String) -> [(token: String, detail: String)] {
        var items: [(token: String, detail: String)] = [
            ("@active", preferences.tr("file đang mở", "open file")),
            ("@selection", preferences.tr("đoạn đang chọn", "selection")),
            ("@problems", preferences.tr("lỗi / cảnh báo", "diagnostics")),
            ("@terminal", preferences.tr("output terminal", "terminal output")),
            ("@git", preferences.tr("thay đổi git", "git changes"))
        ]
        for session in aiService.sessions where session.id != aiService.activeSessionID && !session.messages.isEmpty {
            let slug = AgentMemoryStore.slug(session.title)
            guard !slug.isEmpty else { continue }
            items.append(("@chat:" + slug, preferences.tr("phiên cũ · ", "old chat · ") + session.title))
        }
        for rule in ruleLibrary.rules {
            items.append(("@rule:" + rule.name, preferences.tr("quy tắc · ", "rule · ") + rule.source))
        }
        // Suggestions use the already-loaded tree so typing never walks a large project on the main actor.
        // Typed/pasted mentions that are not in this tree are resolved by AIAgentService at send time with a
        // bounded disk lookup (including lazy folders).
        let loaded = workspace.flattenFiles(in: workspace.fileTree).prefix(4000).map { (token: "@" + workspace.relativePath(for: $0), detail: "") }
        var seen = Set(items.map { $0.token.lowercased() })
        items += loaded.filter { seen.insert($0.token.lowercased()).inserted }
        guard !query.isEmpty else { return Array(items.prefix(60)) }
        let prefix = items.filter { $0.0.dropFirst().lowercased().hasPrefix(query) }
        let rest = items.filter { !$0.0.dropFirst().lowercased().hasPrefix(query) && ($0.0.lowercased().contains(query) || $0.1.lowercased().contains(query)) }
        return Array((prefix + rest).prefix(60))
    }

    private func triggerCount(_ trigger: TriggerMatch) -> Int {
        switch trigger {
        case .slash(let query, _): return slashItems(query: query).count
        case .mention(let query, _): return mentionItems(query: query).count
        }
    }

    private func moveSelection(_ delta: Int) {
        guard let trigger = activeTrigger else { return }
        let count = triggerCount(trigger)
        guard count > 0 else { return }
        triggerSelection = (triggerSelection + delta + count) % count
    }

    /// Puts the highlighted row into the composer. Returns the picked command when it takes no arguments.
    @discardableResult
    private func acceptSelection(in text: String, trigger: TriggerMatch) -> AgentCommand? {
        var updated = text
        var picked: AgentCommand?
        switch trigger {
        case .slash(let query, let range):
            let items = slashItems(query: query)
            guard !items.isEmpty else { return nil }
            let item = items[min(triggerSelection, items.count - 1)]
            updated.replaceSubrange(range, with: item.name + " ")
            if item.hint.isEmpty { picked = item }
        case .mention(let query, let range):
            let items = mentionItems(query: query)
            guard !items.isEmpty else { return nil }
            updated.replaceSubrange(range, with: items[min(triggerSelection, items.count - 1)].token + " ")
        }
        triggerSelection = 0
        lastPromptInput = updated
        promptInput = updated
        return picked
    }

    /// Return typed while the list is open picks the highlighted row (a command without arguments also runs).
    private func handlePromptChange(_ newValue: String) {
        let previous = lastPromptInput
        lastPromptInput = newValue
        guard newValue == previous + "\n" else {
            if newValue.count != previous.count { triggerSelection = 0 }
            return
        }
        guard let trigger = trigger(for: previous), triggerCount(trigger) > 0 else { return }
        if let command = acceptSelection(in: previous, trigger: trigger),
           promptInput.trimmingCharacters(in: .whitespaces) == command.name {
            sendFromComposer()
        }
    }

    /// Slash commands first (they may be handled by the app), then the prompt goes to the active agent.
    private func sendFromComposer() {
        let current = promptInput
        let images = pendingImages
        promptInput = ""
        lastPromptInput = ""
        pendingImages = []
        attachmentNotice = nil
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else {
            submitPrompt(current, images: images)
            return
        }
        let context = commandContext
        Task { @MainActor in
            switch await AgentCommandRunner.run(trimmed, ctx: context) {
            case .handled?:
                break
            case .send(let text)?:
                submitPrompt(text, images: images)
            case .insert(let text)?:
                promptInput = text
                lastPromptInput = text
            case nil:
                submitPrompt(current, images: images)
            }
        }
    }

    private var canSend: Bool {
        !promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty
    }

    public var body: some View {
        let palette = preferences.activePalette

        VStack(spacing: 0) {
            // Top Header Bar
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(hex: palette.accent))
                Text("Agent")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Color(hex: palette.foreground))

                // Provider & Model Menu
                Menu {
                    if claude.isReady, sshService != nil || claude.isVM {
                        Section(preferences.tr("Tài khoản Claude", "Claude account")) {
                            Button {
                                claude.useAsAgent = true
                            } label: {
                                let title = "Claude Code" + (claude.accountLabel.isEmpty ? "" : " · " + claude.accountLabel)
                                if claudeActive {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Label(title, systemImage: "person.badge.key")
                                }
                            }
                        }
                    }
                    if !claudeVM.isReady {
                        Section(preferences.tr("Tài khoản Claude", "Claude account")) {
                            Button {
                                showClaudeSignIn = true
                            } label: {
                                Label(preferences.tr("Claude (đăng nhập)…", "Claude (sign in)…"), systemImage: "person.badge.key")
                            }
                        }
                    }
                    if !aiService.profiles.isEmpty {
                        Section(preferences.tr("Nhà cung cấp", "Providers")) {
                            ForEach(aiService.profiles) { profile in
                                Button {
                                    claudeSSH.useAsAgent = false
                                    claudeVM.useAsAgent = false
                                    aiService.setActiveProfile(profile.id)
                                    if profile.cachedModels.count > 1 {
                                        showModelPicker = true
                                    }
                                } label: {
                                    if aiService.activeProfile?.id == profile.id && (!claudeActive || profile.format == .claudeCode) {
                                        Label(profile.name + (profile.cachedModels.count > 1 ? " · \(profile.cachedModels.count)" : ""), systemImage: "checkmark")
                                    } else {
                                        Text(profile.name + (profile.cachedModels.count > 1 ? " · \(profile.cachedModels.count)" : ""))
                                    }
                                }
                            }
                        }
                    }
                    if let active = aiService.activeProfile, active.cachedModels.count > 1, !claudeActive {
                        Button {
                            showModelPicker = true
                        } label: {
                            Label(preferences.tr("Chọn model (\(active.cachedModels.count))…", "Choose model (\(active.cachedModels.count))…"), systemImage: "list.bullet")
                        }
                    }
                    if let active = aiService.activeProfile {
                        Button {
                            Task { await aiService.refreshModels(for: active.id) }
                        } label: {
                            Label(preferences.tr("Kiểm tra model mới nhất", "Check Latest Models"), systemImage: "arrow.clockwise")
                        }
                    }
                    Button {
                        showConfigSheet = true
                    } label: {
                        Label(preferences.tr("Cấu hình AI...", "Configure AI..."), systemImage: "slider.horizontal.3")
                    }
                } label: {
                    HStack(spacing: 3) {
                        if let active = aiService.activeProfile, active.isLocal {
                            Image(systemName: "wifi.slash")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        Text(claudeActive ? "Claude · " + preferences.tr("tài khoản", "account") : aiService.modelName)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color(hex: palette.currentLineBackground))
                    .cornerRadius(4)
                    .foregroundColor(Color(hex: palette.gutterForeground))
                }

                // Multi-session Thread Switcher
                Menu {
                    Button {
                        aiService.createNewSession()
                    } label: {
                        Label(preferences.tr("Phiên chat mới", "New Chat Thread"), systemImage: "plus.bubble")
                    }
                    if !aiService.sessions.isEmpty {
                        Section(preferences.tr("Lịch sử phiên chat", "Chat Sessions")) {
                            ForEach(aiService.sessions) { session in
                                Button {
                                    aiService.switchSession(to: session.id)
                                } label: {
                                    if session.id == aiService.activeSessionID {
                                        Label(session.title, systemImage: "checkmark")
                                    } else {
                                        Text(session.title)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        showSkillCreatorSheet = true
                    } label: {
                        Label(preferences.tr("Quản lý '/' Skills...", "Manage '/' Skills..."), systemImage: "slash.circle")
                    }
                    Divider()
                    Button(role: .destructive) {
                        if claudeActive { claude.newConversation() } else { aiService.clearConversation() }
                    } label: {
                        Label(preferences.tr("Xóa lịch sử chat", "Clear chat history"), systemImage: "trash")
                    }
                    if let currentID = aiService.activeSessionID, aiService.sessions.count > 1 {
                        Button(role: .destructive) {
                            aiService.deleteSession(id: currentID)
                        } label: {
                            Label(preferences.tr("Xóa phiên hiện tại", "Delete This Thread"), systemImage: "trash.circle")
                        }
                    }
                } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    IDEIconButton(icon: "slider.horizontal.3", label: preferences.tr("Cấu hình AI", "AI settings"),
                                  color: Color(hex: palette.foreground)) { showConfigSheet = true }
                    IDEIconButton(icon: "xmark", label: preferences.tr("Đóng", "Close"),
                                  color: Color(hex: palette.gutterForeground), size: 13) { onClose() }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(hex: palette.headerBackground))

            // Active Context & Quick /Skill + @Mention Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    rulesChip(palette: palette)
                    accountChip(palette: palette)
                    if let active = workspace.activeTab {
                        Button {
                            insertAtEnd("@\(workspace.relativePath(for: active.fileURL)) ")
                        } label: {
                            IDEChipLabel(text: active.title, icon: "doc.text.fill", tint: Color(hex: palette.accent),
                                         foreground: Color(hex: palette.foreground), fill: Color(hex: palette.currentLineBackground),
                                         highlighted: true)
                        }
                    }
                    if workspace.selectedSnippetInActiveTab() != nil {
                        Button {
                            insertAtEnd("@selection ")
                        } label: {
                            IDEChipLabel(text: "@selection", icon: "selection.pin.in.out", tint: .purple,
                                         foreground: Color(hex: palette.foreground), fill: Color(hex: palette.currentLineBackground),
                                         highlighted: true)
                        }
                    }

                    ForEach([
                        ("/fix", preferences.tr("Sửa lỗi file đang mở với /fix", "/fix active file bugs")),
                        ("/ui", preferences.tr("Thiết kế / sửa UI với /ui", "/ui design & polish")),
                        ("/refactor", preferences.tr("Làm sạch & tối ưu với /refactor", "/refactor cleanly")),
                        ("@problems", nil),
                        ("@git", nil)
                    ], id: \.0) { chip, instantPrompt in
                        Button {
                            if let instantPrompt, promptInput.trimmingCharacters(in: .whitespaces).isEmpty {
                                promptInput = "\(chip) \(instantPrompt)"
                            } else {
                                insertAtEnd("\(chip) ")
                            }
                        } label: {
                            IDEChipLabel(text: chip, tint: Color(hex: palette.accent), foreground: Color(hex: palette.foreground),
                                         fill: Color(hex: palette.currentLineBackground), monospaced: true)
                        }
                    }

                    Button {
                        showSkillCreatorSheet = true
                    } label: {
                        IDEChipLabel(text: "Skill", icon: "plus", tint: Color(hex: palette.gutterForeground),
                                     foreground: Color(hex: palette.gutterForeground), fill: Color(hex: palette.currentLineBackground))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(Color(hex: palette.sidebarBackground))
            .sheet(isPresented: $showRules) { AgentRulesSheet(aiService: aiService) }
            .onReceive(NotificationCenter.default.publisher(for: .cityiscodingShowRules)) { _ in showRules = true }
            .task(id: workspace.rootURL) { await ruleLibrary.reload(projectRoot: workspace.rootURL) }

            Divider().overlay(Color.white.opacity(0.08))

            // Messages Stream
            chatStream(palette: palette)

            // Live /Skill and @Mention Autocomplete Popover
            if let trigger = activeTrigger {
                triggerAutocompleteBar(trigger: trigger, palette: palette)
            }

            // Pending Multimodal Image Strip
            if !pendingImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pendingImages) { img in
                            ZStack(alignment: .topTrailing) {
                                if let uiImg = UIImage(data: img.jpegData) {
                                    Image(uiImage: uiImg)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(Color(hex: palette.accent).opacity(0.6), lineWidth: 1)
                                        )
                                }
                                Button {
                                    pendingImages.removeAll { $0.id == img.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 16))
                                        .foregroundColor(.white)
                                        .background(Color.black.opacity(0.7).clipShape(Circle()))
                                }
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .background(Color(hex: palette.headerBackground).opacity(0.85))
            }

            if let attachmentNotice {
                Text(attachmentNotice)
                    .font(.system(size: 10.5))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(hex: palette.headerBackground))
            }

            Divider().overlay(Color.white.opacity(0.1))

            // Composer Input Row
            HStack(alignment: .bottom, spacing: 6) {
                Menu {
                    Button {
                        NativeDocumentPickerPresenter.shared.presentPhotoLibraryPicker(maxCount: 4) { images in
                            for image in images {
                                attachUIImage(image)
                            }
                        }
                    } label: {
                        Label(preferences.tr("Chọn ảnh từ Thư viện", "Choose Photo from Library"), systemImage: "photo.on.rectangle")
                    }

                    Button {
                        NativeDocumentPickerPresenter.shared.presentCameraPicker { image in
                            attachUIImage(image)
                        }
                    } label: {
                        Label(preferences.tr("Chụp ảnh bằng Camera", "Take Photo with Camera"), systemImage: "camera")
                    }

                    Button {
                        if let clipImg = UIPasteboard.general.image {
                            attachUIImage(clipImg)
                        } else {
                            attachmentNotice = preferences.tr("Clipboard hiện chưa có hình ảnh.", "No image found in clipboard.")
                        }
                    } label: {
                        Label(preferences.tr("Dán ảnh từ Clipboard", "Paste Image from Clipboard"), systemImage: "doc.on.clipboard")
                    }

                    Divider()

                    Button {
                        insertAtEnd("/")
                    } label: {
                        Label(preferences.tr("Gắn Skill ('/')", "Insert '/' Skill"), systemImage: "slash.circle")
                    }

                    Button {
                        insertAtEnd("@")
                    } label: {
                        Label(preferences.tr("Tag File / Context ('@')", "Tag File / Context ('@')"), systemImage: "at")
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(Color(hex: palette.accent))
                        .frame(width: 28, height: 32)
                }

                Group {
                    if #available(iOS 16.0, *) {
                        TextField(
                            preferences.tr("Gõ / (Skill), @ (File) hoặc đính ảnh...", "Type / (Skill), @ (File) or attach image..."),
                            text: $promptInput,
                            axis: .vertical
                        )
                        .lineLimit(1...4)
                    } else {
                        TextField(
                            preferences.tr("Gõ / (Skill), @ (File) hoặc đính ảnh...", "Type / (Skill), @ (File) or attach image..."),
                            text: $promptInput
                        )
                    }
                }
                .font(.system(size: 13))
                .padding(8)
                .background(Color(hex: palette.editorBackground))
                .foregroundColor(Color(hex: palette.foreground))
                .cornerRadius(8)
                .onChange(of: promptInput) { handlePromptChange($0) }
                .modifier(ArrowKeySelection(active: activeTrigger != nil, move: { moveSelection($0) }, accept: {
                    if let trigger = activeTrigger, let command = acceptSelection(in: promptInput, trigger: trigger),
                       promptInput.trimmingCharacters(in: .whitespaces) == command.name {
                        sendFromComposer()
                    }
                }))

                if aiService.isThinking || !aiService.activityStatus.isEmpty || (claudeActive && claude.isRunning) {
                    Button {
                        stopCurrent()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.red.opacity(0.85))
                    }
                } else {
                    Button {
                        sendFromComposer()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 26))
                            .foregroundColor(!canSend ? .gray : Color(hex: palette.accent))
                    }
                    .disabled(!canSend)
                }
            }
            .padding(8)
            .background(Color(hex: palette.headerBackground))
        }
        .background(Color(hex: palette.sidebarBackground))
        .task {
            await aiService.refreshStaleModelsIfNeeded()
        }
        .onAppear {
            aiService.editApplier = { [weak workspace] rel, body in
                workspace?.applyAgentFileEdit(relativePath: rel, newContent: body)
            }
            aiService.commandWorkingDirectory = { [weak workspace] in
                AlpineRuntimeService.shared.guestPath(for: workspace?.rootURL)
            }
            aiService.projectRootProvider = { [weak workspace] in workspace?.rootURL }
            aiService.toolHost = Self.toolHost(for: workspace)
            CursorCLIService.workspaceBridge = CursorCLIService.WorkspaceBridge(
                guestDirectory: { [weak workspace] in
                    workspace.map { AlpineRuntimeService.shared.guestPath(for: $0.rootURL) }
                },
                hostRoot: { [weak workspace] in workspace?.rootURL },
                saveEditors: { [weak workspace] in workspace?.saveAllTabs() },
                reloadFromDisk: { [weak workspace] in
                    workspace?.reloadOpenTabsFromDisk()
                    workspace?.reloadTree()
                })
            lastPromptInput = promptInput
            let root = workspace.rootURL
            Task {
                await AgentSkillLibrary.shared.reload(projectRoot: root)
                await ProjectMapService.shared.ensureFresh(root: root)
            }
        }
        .sheet(isPresented: $showConfigSheet) {
            AIProviderSettingsSheet(aiService: aiService)
        }
        .sheet(isPresented: $showModelPicker) {
            if let active = aiService.activeProfile {
                AIModelPickerSheet(
                    title: active.name,
                    models: active.cachedModels,
                    selectedID: active.resolvedModelID
                ) { model in
                    claudeSSH.useAsAgent = false
                    claudeVM.useAsAgent = false
                    aiService.setActiveProfile(active.id)
                    aiService.selectFixedModel(model.id, for: active.id)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cityiscodingShowSkills)) { _ in showSkillCreatorSheet = true }
        .sheet(isPresented: $showSkillCreatorSheet) {
            AgentSkillsSheet(aiService: aiService)
        }
    }

    // MARK: - Rules

    /// "Rules 3 · reviewer": what every model will be told, one tap from the list.
    private func rulesChip(palette: IDEColorPalette) -> some View {
        let count = ruleLibrary.rules.filter { ruleLibrary.isEnabled($0) }.count
        let role = aiService.roleName
        return Button {
            showRules = true
        } label: {
            IDEChipLabel(text: preferences.tr("Quy tắc", "Rules") + (count > 0 ? " \(count)" : "") + (role.map { " · " + $0 } ?? ""),
                         icon: "list.bullet.rectangle", tint: Self.agentTint, foreground: Color(hex: palette.foreground),
                         fill: Color(hex: palette.currentLineBackground), highlighted: role != nil)
        }
    }

    /// Which account of the active agent CLI is in use; one tap to switch.
    @ViewBuilder
    private func accountChip(palette: IDEColorPalette) -> some View {
        let format = aiService.activeProfile?.format
        let kind: AgentAccountKind? = claudeActive || format == .claudeCode ? .claude
            : (format == .copilotCLI ? .copilot : (format == .cursorCLI ? .cursor : (format == .codexCLI ? .codex : nil)))
        let account = kind.map { accounts.current($0) }
        Button {
            showAccounts = true
        } label: {
            IDEChipLabel(text: account.map { $0.info.hasPrefix("@") || $0.info.contains("@") ? $0.info : $0.label }
                            ?? preferences.tr("Tài khoản", "Accounts"),
                         icon: "person.crop.circle", tint: Color(hex: palette.accent), foreground: Color(hex: palette.foreground),
                         fill: Color(hex: palette.currentLineBackground))
        }
        .sheet(isPresented: $showAccounts) { AgentAccountsSheet(preferences: preferences) }
        .task(id: vmSSH.connected) { await accounts.publishToVM() }
    }

    private func claudeSignedIn() {
        let waiting = !claudeActive && aiService.messages.last?.stop?.kind == .signInClaude
        guard showClaudeSignIn || waiting else { return }
        showClaudeSignIn = false
        useClaude()
        if waiting { resendToClaude(aiService.messages.last { $0.role == .user && !$0.isToolReport }?.text) }
    }

    private func claudeSignedInAgain() {
        guard claudeVMActive, !claude.isRunning, let last = claude.messages.last, last.role == .error,
              AgentStopInfo.isClaudeAuthFailure(last.text) else { return }
        resendToClaude(claude.messages.last { $0.role == .user }?.text)
    }

    private func useClaude() {
        claudeSSH.useAsAgent = false
        claudeVM.useAsAgent = true
    }

    private func resendToClaude(_ text: String?) {
        guard let text, !text.isEmpty else { return }
        Task {
            // The status is applied first, so the message goes to the Claude conversation.
            try? await Task.sleep(nanoseconds: 300_000_000)
            if claudeVMActive { submitPrompt(text) }
        }
    }

    // MARK: - Claude account conversation

    @ViewBuilder
    private func claudeConversation(palette: IDEColorPalette) -> some View {
        if claude.messages.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Label(preferences.tr("Đang dùng tài khoản Claude", "Using your Claude account"), systemImage: "person.badge.key")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color(hex: palette.accent))
                Text(claude.isVM ? preferences.tr(
                    "Prompt chạy bằng Claude Code chính thức trong máy ảo terminal, thư mục \(claude.workingDirectory) (= dự án trên iPhone, Tệp › Cityiscoding › root). Claude sửa trực tiếp file của dự án.",
                    "Prompts run with the official Claude Code in the terminal VM, folder \(claude.workingDirectory) (= the iPhone project, Files › Cityiscoding › root). Claude edits the project files directly."
                ) : preferences.tr(
                    "Prompt chạy bằng Claude Code chính thức trên máy chủ SSH của bạn, trong thư mục \(claude.workingDirectory). Claude tự đọc/sửa file ở đó; mở Claude Code (menu model) để đổi thư mục, quyền và đồng bộ về máy.",
                    "Prompts run with the official Claude Code on your SSH host, in the folder \(claude.workingDirectory). Claude reads/edits files there; open Claude Code (model menu) to change the folder, permissions and sync back."
                ))
                .font(.system(size: 11.5))
                .foregroundColor(Color(hex: palette.gutterForeground))
            }
            .padding(10)
        }
        let turns = AgentTimeline.turns(from: claude.messages, isRunning: claude.isRunning)
        ForEach(turns) { turn in
            let live = claude.isRunning && turn.id == turns.last?.id
            if turn.userText != nil {
                claudeTurn(turn, live: live, palette: palette)
                    .id(turn.id)
                    .trackChatRow(turn.id, space: Self.chatSpace)
            } else {
                // A long run is hundreds of steps in one reply. As one row, every streamed line made SwiftUI lay
                // the whole reply out again: 2.2–2.5 s main-thread hangs on a hot iPhone (Debug.txt 12:32–12:33,
                // 2026-12-07) and a chat that felt frozen. In chunks the LazyVStack builds only what is on screen
                // and a new line touches the last chunk only.
                let chunks = AgentTimeline.chunks(turn.items, size: 12)
                ForEach(Array(chunks.enumerated()), id: \.offset) { index, chunk in
                    claudeReplyChunk(chunk, first: index == 0, live: live && index == chunks.count - 1, palette: palette)
                        .id(index == 0 ? AnyHashable(turn.id) : AnyHashable("\(turn.id)-\(index)"))
                        .modifier(TrackFirstChunk(first: index == 0, id: turn.id, space: Self.chatSpace))
                }
            }
        }
        if claude.isRunning {
            let service = claude
            AgentStatusLine(status: claudeStatus,
                            startedAt: { service.runStartedAt },
                            received: { service.receivedCharacters },
                            palette: palette, tint: Self.agentTint)
        } else {
            if !claude.runNote.isEmpty {
                Text(claude.runNote)
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 10)
            }
            if let last = claude.messages.last, last.role == .error, claude.isVM, AgentStopInfo.isClaudeAuthFailure(last.text) {
                AgentClaudeSignIn(palette: palette, expired: true).padding(.horizontal, 10)
            } else if claude.messages.last?.role == .error {
                Button {
                    submitPrompt(preferences.tr("Tiếp tục nhiệm vụ đang dở từ đúng chỗ dừng.", "Continue the unfinished task from where it stopped."))
                } label: {
                    Label(preferences.tr("Tiếp tục", "Continue"), systemImage: "play.fill")
                        .font(.system(size: 11, weight: .bold))
                }
                .padding(.horizontal, 10)
            }
        }
    }

    /// What Claude Code is doing right now: the running step, else thinking.
    private var claudeStatus: String {
        if let step = claude.messages.reversed().compactMap({ $0.activity }).first(where: { $0.state == .running }) {
            return step.verb + (step.detail.isEmpty ? "" : " · " + String(step.detail.prefix(80)))
        }
        return claude.runNote.isEmpty ? preferences.tr("Claude đang suy luận…", "Claude is thinking…") : claude.runNote
    }

    @ViewBuilder
    private func claudeTurn(_ turn: AgentTurn, live: Bool, palette: IDEColorPalette) -> some View {
        if let text = turn.userText {
            VStack(alignment: .leading, spacing: 5) {
                Label(preferences.tr("Bạn", "You"), systemImage: "person")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color(hex: palette.accent))
                Text(userText(text))
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(hex: palette.foreground))
                    .textSelection(.enabled)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(hex: palette.accent).opacity(0.14))
            .cornerRadius(10)
        } else {
            VStack(alignment: .leading, spacing: 9) {
                AgentReplyHeader(title: "Claude Code" + (claude.accountLabel.isEmpty ? "" : " · " + claude.accountLabel),
                                 model: claude.sessionModel, palette: palette, tint: .orange)
                AgentTimelineView(items: turn.items, isStreaming: live, palette: palette, tint: .orange, markdown: renderedMarkdown)
            }
            .padding(.horizontal, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func claudeReplyChunk(_ items: [AgentTimelineItem], first: Bool, live: Bool, palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if first {
                AgentReplyHeader(title: "Claude Code" + (claude.accountLabel.isEmpty ? "" : " · " + claude.accountLabel),
                                 model: claude.sessionModel, palette: palette, tint: .orange)
            }
            AgentTimelineView(items: items, isStreaming: live, palette: palette, tint: .orange, markdown: renderedMarkdown)
        }
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Trigger list (/ commands, @ context)

    @ViewBuilder
    private func triggerAutocompleteBar(trigger: TriggerMatch, palette: IDEColorPalette) -> some View {
        let isSlash: Bool = { if case .slash = trigger { return true }; return false }()
        let count = triggerCount(trigger)
        let selected = count == 0 ? 0 : min(triggerSelection, count - 1)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(isSlash
                     ? (claudeActive ? "Claude Code · " : "") + preferences.tr("Lệnh", "Commands") + " (\(count))"
                     : preferences.tr("Ngữ cảnh", "Context") + " (\(count))")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                Spacer()
                Button { moveSelection(-1) } label: { Image(systemName: "chevron.up") }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button { moveSelection(1) } label: { Image(systemName: "chevron.down") }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Button {
                    if let command = acceptSelection(in: promptInput, trigger: trigger),
                       promptInput.trimmingCharacters(in: .whitespaces) == command.name {
                        sendFromComposer()
                    }
                } label: { Image(systemName: "return") }
                if isSlash {
                    Button { showSkillCreatorSheet = true } label: { Image(systemName: "plus.circle") }
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(Self.agentTint)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        switch trigger {
                        case .slash(let query, _):
                            let items = slashItems(query: query)
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                triggerRow(index: index, selected: index == selected, palette: palette,
                                           title: item.name, hint: item.hint, detail: item.summary, badge: item.group) {
                                    triggerSelection = index
                                    acceptSelection(in: promptInput, trigger: trigger)
                                }
                                .id(index)
                            }
                        case .mention(let query, _):
                            let items = mentionItems(query: query)
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                triggerRow(index: index, selected: index == selected, palette: palette,
                                           title: item.token, hint: "", detail: item.detail, badge: nil) {
                                    triggerSelection = index
                                    acceptSelection(in: promptInput, trigger: trigger)
                                }
                                .id(index)
                            }
                        }
                    }
                }
                .frame(maxHeight: 210)
                .onChange(of: triggerSelection) { value in
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(value, anchor: .center) }
                }
            }
            if count == 0 {
                Text(isSlash ? preferences.tr("Không có lệnh khớp — Enter sẽ gửi như văn bản.", "No matching command — Enter sends it as text.")
                             : preferences.tr("Không có mục khớp.", "Nothing matches."))
                    .font(.system(size: 11))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .padding(8)
            }
        }
        .background(Color(hex: palette.currentLineBackground))
        .cornerRadius(8)
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func triggerRow(index: Int, selected: Bool, palette: IDEColorPalette, title: String, hint: String,
                            detail: String, badge: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(selected ? .white : Self.agentTint)
                    .lineLimit(1)
                    .layoutPriority(2)
                if !hint.isEmpty {
                    Text(hint)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(selected ? .white.opacity(0.75) : Color(hex: palette.gutterForeground))
                        .lineLimit(1)
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(selected ? .white.opacity(0.9) : Color(hex: palette.foreground).opacity(0.8))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(selected ? .white.opacity(0.8) : Color(hex: palette.gutterForeground))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Self.agentTint.opacity(0.55) : Color.clear)
            .cornerRadius(5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }


    // MARK: - Helpers
    private func insertAtEnd(_ token: String) {
        if !promptInput.isEmpty && !promptInput.hasSuffix(" ") && !promptInput.hasSuffix("\n") && token != "/" && token != "@" {
            promptInput += " "
        }
        promptInput += token
    }

    private func attachUIImage(_ image: UIImage) {
        guard let compressed = NativeDocumentPickerPresenter.downscaleAndCompress(image) else { return }
        pendingImages.append(AIAttachmentImage(
            jpegData: compressed.data,
            width: compressed.width,
            height: compressed.height
        ))
        attachmentNotice = nil
    }

    // MARK: - Chat stream

    @ViewBuilder
    private func chatStream(palette: IDEColorPalette) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if claudeActive {
                        claudeConversation(palette: palette)
                    } else {
                        ForEach(aiService.messages) { msg in
                            if let chunks = Self.replyChunks(msg), chunks.count > 1 {
                                // Same as the Claude conversation: a long reply as one row made every streamed token lay the
                                // whole reply out again (main-thread hangs on a hot iPhone). In rows of about 12 lines the
                                // LazyVStack builds only what is on screen and a new token touches the last row only.
                                ForEach(Array(chunks.enumerated()), id: \.offset) { index, chunk in
                                    chatBubble(msg, palette: palette, chunk: chunk, first: index == 0, last: index == chunks.count - 1)
                                        .id(index == 0 ? AnyHashable(msg.id) : AnyHashable("\(msg.id)-\(index)"))
                                        .modifier(TrackFirstChunk(first: index == 0, id: msg.id, space: Self.chatSpace))
                                }
                            } else {
                                messageBubble(msg, palette: palette)
                                    .id(msg.id)
                                    .trackChatRow(msg.id, space: Self.chatSpace)
                            }
                        }
                        if aiService.isThinking || !aiService.activityStatus.isEmpty {
                            AgentStatusLine(status: aiService.activityStatus.isEmpty
                                                ? preferences.tr("Agent đang làm việc…", "Agent is working…")
                                                : aiService.activityStatus,
                                            startedAt: { [monitor = aiService.monitor] in monitor.snapshot.taskStartedAt },
                                            received: { [monitor = aiService.monitor] in monitor.snapshot.totalCharsReceived },
                                            palette: palette, tint: Self.agentTint,
                                            onTap: { showRunDetails = true })
                                .id("thinking-indicator")
                        }
                    }
                    if showClaudeSignIn {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label(preferences.tr("Đăng nhập Claude", "Sign in to Claude"), systemImage: "sparkles")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Color(hex: palette.foreground))
                                Spacer()
                                Button { showClaudeSignIn = false } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)) }
                            }
                            AgentClaudeSignIn(palette: palette)
                        }
                        .padding(10)
                        .background(Color(hex: palette.currentLineBackground))
                        .cornerRadius(10)
                    }
                    Color.clear.frame(height: 1).id("chat-end")
                }
                .padding(10)
                .background(ChatScrollProbe { byReader, distance in
                    guard chatScroll.ready else { return }
                    if byReader {
                        chatScroll.lastUserScroll = Date()
                        let atBottom = distance < 60
                        if followingChat != atBottom { followingChat = atBottom }
                    } else if distance < 24, !followingChat {
                        followingChat = true
                    }
                })
            }
            .coordinateSpace(name: Self.chatSpace)
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { chatScroll.height = geometry.size.height }
                    .onChange(of: geometry.size.height) { chatScroll.height = $0 }
            })
            .onPreferenceChange(ChatRowFramesKey.self) { frames in
                guard chatScroll.ready else { return }
                ChatScrollMemory.shared.remember(
                    followingChat ? nil : ChatScrollMemory.topPosition(frames: frames, viewportHeight: chatScroll.height),
                    for: chatScroll.chat)
            }
            .overlay(alignment: .bottomTrailing) {
                if !followingChat {
                    Button {
                        followingChat = true
                        ChatScrollMemory.shared.remember(nil, for: chatScroll.chat)
                        withAnimation { proxy.scrollTo("chat-end", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Self.agentTint.opacity(0.92)))
                            .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                    }
                    .padding(10)
                    .accessibilityLabel(preferences.tr("Xuống cuối", "Scroll to bottom"))
                }
            }
            .onAppear { restoreChat(proxy) }
            .onDisappear { ChatScrollMemory.shared.save() }
            .onChange(of: chatKey) { _ in restoreChat(proxy) }
            .onChange(of: aiService.messages.count) { _ in
                guard !claudeActive, chatScroll.ready else { return }
                // Sending a message always jumps to it.
                if aiService.messages.last?.role == .user { followingChat = true }
                else if chatScroll.userScrolling { return }
                if followingChat { withAnimation { proxy.scrollTo("chat-end", anchor: .bottom) } }
            }
            .onChange(of: aiService.streamRevision) { _ in
                if !claudeActive, followingChat, !chatScroll.userScrolling { proxy.scrollTo("chat-end", anchor: .bottom) }
            }
            .onChange(of: claude.messages.count) { _ in
                guard claudeActive, chatScroll.ready else { return }
                if claude.messages.last?.role == .user { followingChat = true }
                else if chatScroll.userScrolling { return }
                if followingChat { withAnimation { proxy.scrollTo("chat-end", anchor: .bottom) } }
            }
            .onChange(of: claude.messages) { _ in
                if claudeActive, followingChat, !chatScroll.userScrolling { proxy.scrollTo("chat-end", anchor: .bottom) }
            }
            .modifier(ClaudeSignInWatcher(
                ready: claudeVM.isReady,
                phase: claudeVM.loginPhase,
                // Signed in from the chat: Claude becomes the agent and the waiting message is sent.
                onReady: { claudeSignedIn() },
                // A new sign-in after Claude refused the old one.
                onSignedInAgain: { claudeSignedInAgain() }))
            // Signed in to Copilot from the chat: send the message that was waiting for it.
            .onChange(of: copilot.loginSucceededCount) { _ in
                guard !claudeActive, aiService.messages.last?.stop?.kind == .signInCopilot else { return }
                Task { await aiService.retryLastRequest() }
            }
        }
        .sheet(isPresented: $showRunDetails) { AgentRunDetailSheet(monitor: aiService.monitor, status: aiService.activityStatus) }
        .sheet(isPresented: $showBrowser) { AgentBrowserSheet() }
    }

    // MARK: - Scroll position

    private static let chatSpace = "agentChat"

    private var chatKey: String {
        claudeActive ? (claude.isVM ? "claude-vm" : "claude-ssh") : (aiService.activeSessionID?.uuidString ?? "chat")
    }

    /// Puts the chat back where it was left; a chat left at the bottom opens at the bottom and follows.
    private func restoreChat(_ proxy: ScrollViewProxy) {
        let chat = chatKey
        chatScroll.ready = false
        chatScroll.chat = chat
        let saved = ChatScrollMemory.shared.position(for: chat)
        followingChat = saved == nil
        let scroll = {
            if let saved {
                proxy.scrollTo(saved.message, anchor: UnitPoint(x: 0.5, y: saved.anchor))
            } else {
                proxy.scrollTo("chat-end", anchor: .bottom)
            }
        }
        // Rows are laid out lazily: once to get near, once more when their real heights are known.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { scroll() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            scroll()
            if chatScroll.chat == chat { chatScroll.ready = true }
        }
    }

    // MARK: - Message Bubbles & Diff Cards

    @ViewBuilder
    private func messageBubble(_ msg: AIChatMessage, palette: IDEColorPalette) -> some View {
        if msg.isToolReport {
            DisclosureGroup {
                Text(String(msg.text.prefix(6000)))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label(preferences.tr("Kết quả công cụ gửi lại model", "Tool results sent back to the model"), systemImage: "arrow.uturn.up")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(hex: palette.currentLineBackground).opacity(0.6))
            .cornerRadius(8)
        } else if msg.role == .system {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10, weight: .semibold))
                Text(msg.text)
                    .font(.system(size: 11))
                    .textSelection(.enabled)
            }
            .foregroundColor(Color(hex: palette.gutterForeground))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(hex: palette.currentLineBackground).opacity(0.6))
            .cornerRadius(8)
        } else {
            chatBubble(msg, palette: palette)
        }
    }

    private static var markdownCache: [String: AttributedString] = [:]

    private func renderedMarkdown(_ text: String) -> AttributedString {
        if let cached = Self.markdownCache[text] { return cached }
        let rendered = Self.parsedMarkdown(text)
        if Self.markdownCache.count > 300 { Self.markdownCache.removeAll() }
        Self.markdownCache[text] = rendered
        return rendered
    }

    private static func parsedMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        // A single "~" (as in ~/project) would otherwise strike text through up to the next one.
        let escaped = text.replacingOccurrences(of: "(?<!~)~(?!~)", with: "\\\\~", options: .regularExpression)
        return (try? AttributedString(markdown: escaped, options: options)) ?? AttributedString(text)
    }

    /// What the user typed or pasted, as plain text (terminal output is not markdown); very long pastes are folded.
    private func userText(_ text: String) -> AttributedString {
        guard text.count > 1600 else { return AttributedString(text) }
        return AttributedString(String(text.prefix(1200)) + "\n… (+\(text.count - 1200) ký tự, model đọc được toàn bộ)")
    }

    /// The agent's file and project tools, bound to the editor.
    @MainActor
    static func toolHost(for workspace: WorkspaceManager) -> AgentToolHost {
        func projects(_ workspace: WorkspaceManager?) -> [URL] {
            workspace?.refreshAvailableWorkspaces()
            return workspace?.availableWorkspaces ?? []
        }
        return AgentToolHost(
            projectRoot: { [weak workspace] in workspace?.rootURL },
            projectsFolder: { [weak workspace] in workspace?.documentsDirectory ?? AlpineStorage.shared.projectsDirectory },
            homeFolder: { VirtualMachineService.shared.linuxHomeDirectory },
            editorContent: { [weak workspace] url in
                workspace?.openTabs.first { $0.fileURL.standardizedFileURL == url.standardizedFileURL }?.content
            },
            filesChanged: { [weak workspace] in workspace?.reloadTree() },
            listProjects: { [weak workspace] in
                guard let workspace else { return "(chưa mở dự án)" }
                let current = workspace.rootURL.standardizedFileURL.path
                let currentName = workspace.rootURL.lastPathComponent
                let folders = projects(workspace)
                var names = folders.map { folder in
                    let marker = folder.standardizedFileURL.path == current ? " (đang mở)" : ""
                    return folder.lastPathComponent + marker + " → " + folder.path
                }
                if !folders.contains(where: { $0.standardizedFileURL.path == current }) {
                    names.insert(currentName + " (đang mở) → " + workspace.rootURL.path, at: 0)
                }
                return names.isEmpty ? currentName + " (đang mở) → " + workspace.rootURL.path : names.joined(separator: ", ")
            },
            createProject: { [weak workspace] name in
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, let workspace else { return "Thiếu tên dự án." }
                workspace.createNewProjectWorkspace(named: clean)
                return "Đã tạo và mở dự án \(workspace.rootURL.lastPathComponent)."
            },
            openProject: { [weak workspace] name in
                let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let workspace else { return "Chưa mở workspace." }
                let folders = projects(workspace)
                let normalized = wanted.lowercased().replacingOccurrences(of: "-", with: " ")
                let folder = folders.first(where: { $0.lastPathComponent.caseInsensitiveCompare(wanted) == .orderedSame })
                    ?? folders.first(where: { $0.lastPathComponent.lowercased().contains(wanted.lowercased()) })
                    ?? folders.first(where: { $0.lastPathComponent.lowercased().replacingOccurrences(of: "-", with: " ").contains(normalized) })
                guard let folder else {
                    return "Không có dự án “\(wanted)”. Các dự án hiện có: \(workspace.rootURL.lastPathComponent), \(folders.map(\.lastPathComponent).joined(separator: ", "))"
                }
                workspace.switchWorkspaceFolder(to: folder)
                return "Đã mở dự án \(folder.lastPathComponent) tại \(folder.path)."
            },
            deleteProject: { [weak workspace] name in
                let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let workspace,
                      let folder = projects(workspace).first(where: { $0.lastPathComponent.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                    return "Không có dự án “\(wanted)”."
                }
                if folder.standardizedFileURL.path == workspace.rootURL.standardizedFileURL.path {
                    workspace.switchWorkspaceFolder(to: workspace.documentsDirectory)
                }
                do {
                    _ = try AgentTools.moveToTrash(folder, trash: workspace.documentsDirectory.appendingPathComponent(".trash", isDirectory: true))
                    workspace.refreshAvailableWorkspaces()
                    return "Đã chuyển dự án \(folder.lastPathComponent) vào thùng rác (.trash, khôi phục được)."
                } catch {
                    return "Không xoá được: \(error.localizedDescription)"
                }
            }
        )
    }

    /// An assistant reply's timeline in rows of about 12 lines; nil for anything shown as one row.
    private static func replyChunks(_ msg: AIChatMessage) -> [[AgentTimelineItem]]? {
        guard msg.role == .assistant, !msg.isToolReport, !msg.text.isEmpty else { return nil }
        return AgentTimeline.chunks(timelineItems(msg), size: 12)
    }

    /// One message, or one row of a long reply: `chunk` is that row's timeline; the header comes with the first row and
    /// the edits, commands and footer with the last.
    @ViewBuilder
    private func chatBubble(_ msg: AIChatMessage, palette: IDEColorPalette, chunk: [AgentTimelineItem]? = nil,
                            first: Bool = true, last: Bool = true) -> some View {
        let pendingEditsCount = msg.proposedEdits.filter { $0.state == .pending }.count

        VStack(alignment: .leading, spacing: 9) {
            if !first {
                AgentTimelineView(items: chunk ?? [], isStreaming: msg.isStreaming && last, palette: palette,
                                  tint: Self.agentTint, markdown: renderedMarkdown)
            } else if msg.role == .user {
                Label(preferences.tr("Bạn", "You"), systemImage: "person")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color(hex: palette.accent))
            } else {
                AgentReplyHeader(title: msg.providerLabel ?? "Cityiscoding Agent", model: msg.modelLabel ?? "", palette: palette, tint: Self.agentTint)
                if let applied = msg.appliedRules {
                    Button {
                        showRules = true
                    } label: {
                        Label(applied.joined(separator: ", "), systemImage: "list.bullet.rectangle")
                            .font(.system(size: 9.5))
                            .lineLimit(1)
                            .foregroundColor(Color(hex: palette.gutterForeground))
                    }
                    .buttonStyle(.plain)
                }
            }

            if first, !msg.attachedImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(msg.attachedImages) { img in
                            if let uiImg = UIImage(data: img.jpegData) {
                                Image(uiImage: uiImg)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 72, height: 72)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
            }

            if first, let thought = msg.reasoning, !thought.isEmpty {
                AgentTimelineView(items: [.thinking(thought)], isStreaming: false, palette: palette, tint: Self.agentTint,
                                  markdown: renderedMarkdown)
            }

            if !first {
                EmptyView()
            } else if msg.isStreaming && msg.text.isEmpty {
                // The status line below says what is being waited for.
                AgentDot(color: Self.agentTint, pulsing: true)
            } else if msg.role == .user {
                Text(userText(msg.text))
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(hex: palette.foreground))
                    .textSelection(.enabled)
            } else {
                AgentTimelineView(items: chunk ?? Self.timelineItems(msg), isStreaming: msg.isStreaming && last,
                                  palette: palette, tint: Self.agentTint, markdown: renderedMarkdown)
            }

            if last {
                if pendingEditsCount > 1 {
                    HStack(spacing: 8) {
                        Button {
                            aiService.acceptAllEdits(in: msg.id) { rel, body in
                                workspace.applyAgentFileEdit(relativePath: rel, newContent: body)
                            }
                        } label: {
                            Label(preferences.tr("Accept All (\(pendingEditsCount))", "Accept All (\(pendingEditsCount))"), systemImage: "checkmark.circle.fill")
                                .font(.system(size: 10.5, weight: .bold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.85))
                                .foregroundColor(.black)
                                .cornerRadius(6)
                        }

                        Button {
                            aiService.rejectAllEdits(in: msg.id)
                        } label: {
                            Label(preferences.tr("Reject All", "Reject All"), systemImage: "xmark.circle")
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.red.opacity(0.18))
                                .foregroundColor(.red)
                                .cornerRadius(6)
                        }
                    }
                }

                if msg.proposedEdits.count > 1 {
                    // Cursor-style summary of the whole change set.
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc")
                        Text(preferences.tr("\(msg.proposedEdits.count) file đã sửa", "\(msg.proposedEdits.count) files changed"))
                        Text("+\(msg.proposedEdits.reduce(0) { $0 + $1.addedCount })").foregroundColor(.green)
                        Text("−\(msg.proposedEdits.reduce(0) { $0 + $1.removedCount })").foregroundColor(.red)
                    }
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                }
                ForEach(msg.proposedEdits) { edit in
                    diffCard(messageID: msg.id, edit: edit, palette: palette)
                }

                if !msg.toolCalls.isEmpty {
                    let unlisted = Self.callsWithoutLine(msg)
                    if !unlisted.isEmpty { AgentStepGroup(steps: unlisted.map { Self.activity(for: $0) }, palette: palette) }
                    if msg.toolCalls.contains(where: { $0.name == "browse" }) { browserButton(msg.toolCalls, palette: palette) }
                }

                ForEach(msg.proposedCommands) { command in
                    commandCard(messageID: msg.id, command: command, palette: palette)
                }

                if let stop = msg.stop {
                    // Actions only make sense on the newest reply.
                    let isLast = msg.id == aiService.messages.last?.id && !aiService.isThinking
                    AgentStopCard(info: stop, palette: palette,
                                  onContinue: isLast ? { continueStoppedTask() } : nil,
                                  onRetry: isLast ? { retryStoppedRequest() } : nil,
                                  onChangeModel: isLast ? { changeModel() } : nil)
                } else if msg.role == .assistant, !msg.isStreaming, let elapsed = msg.elapsed {
                    Text(replyFooter(msg, elapsed: elapsed))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
            }
        }
        .padding(.horizontal, msg.role == .user ? 9 : 3)
        .padding(.vertical, msg.role == .user ? 9 : 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(msg.role == .user ? Color(hex: palette.accent).opacity(0.14) : Color.clear)
        .cornerRadius(10)
    }

    private func replyFooter(_ msg: AIChatMessage, elapsed: Double) -> String {
        var parts = ["✓ " + (elapsed < 60 ? "\(Int(elapsed.rounded()))s" : "\(Int(elapsed) / 60)m\(Int(elapsed) % 60)s")]
        let textSteps = AgentTimeline.parse(msg.text, isStreaming: false).reduce(0) { total, item in
            if case .steps(let steps) = item { return total + steps.count }
            return total
        }
        let steps = textSteps + Self.callsWithoutLine(msg).count + msg.proposedCommands.filter { $0.state == .done }.count
        if steps > 0 { parts.append(preferences.tr("\(steps) bước", "\(steps) steps")) }
        if !msg.proposedEdits.isEmpty { parts.append(preferences.tr("\(msg.proposedEdits.count) file", "\(msg.proposedEdits.count) files")) }
        return parts.joined(separator: " · ")
    }

    /// The reply's text with every tool line carrying its result.
    private static func timelineItems(_ msg: AIChatMessage) -> [AgentTimelineItem] {
        let items = AgentTimeline.parse(msg.text, isStreaming: msg.isStreaming, results: msg.toolResults ?? [:])
        var own: [String: AgentActivity] = [:]
        for call in msg.toolCalls { own[call.id.uuidString] = activity(for: call) }
        return AgentTimeline.overlay(items, own)
    }

    /// Tool calls that have no line in the text to show their result on.
    private static func callsWithoutLine(_ msg: AIChatMessage) -> [AgentToolCall] {
        msg.toolCalls.filter { !msg.text.contains(AgentTimeline.toolTag($0.id.uuidString)) }
    }

    private static func activity(for call: AgentToolCall) -> AgentActivity {
        let detail = call.summary.hasPrefix(call.name + " ") ? String(call.summary.dropFirst(call.name.count + 1)) : ""
        let state: AgentActivity.State = call.state == .pending ? .running : (call.state == .done ? .done : .failed)
        return AgentActivity(id: call.id.uuidString, name: call.name, detail: detail, state: state, output: AgentToolResult.clipped(call.result))
    }

    private func continueStoppedTask() {
        Task {
            if !(await aiService.continueTask()) {
                submitPrompt(preferences.tr("Tiếp tục nhiệm vụ đang dở từ đúng chỗ dừng.", "Continue the unfinished task from where it stopped."))
            }
        }
    }

    private func retryStoppedRequest() {
        Task {
            if !(await aiService.retryLastRequest()),
               let last = aiService.messages.last(where: { $0.role == .user && !$0.isToolReport }) {
                submitPrompt(last.text, images: last.attachedImages)
            }
        }
    }

    private func changeModel() {
        if let active = aiService.activeProfile, active.cachedModels.count > 1 {
            showModelPicker = true
        } else {
            showConfigSheet = true
        }
    }

    @ViewBuilder
    private func diffCard(messageID: UUID, edit: AgentProposedEdit, palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "doc.text.fill")
                    .foregroundColor(Color(hex: palette.accent))
                Text(edit.relativePath)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: palette.foreground))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .onTapGesture { openEditedFile(edit.relativePath, line: edit.hunks.first?.oldLine) }
                if !edit.existedBeforeEdit {
                    Text(preferences.tr("mới", "new"))
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .background(Color.green.opacity(0.25))
                        .foregroundColor(.green)
                        .cornerRadius(3)
                } else if edit.newContent.isEmpty && !edit.isPartial {
                    Text(preferences.tr("đã xoá", "deleted"))
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .background(Color.red.opacity(0.25))
                        .foregroundColor(.red)
                        .cornerRadius(3)
                }
                Text("+\(edit.addedCount)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.green)
                Text("−\(edit.removedCount)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.red)
                if edit.isPartial {
                    ProgressView().scaleEffect(0.6)
                    Text(preferences.tr("đang viết", "writing"))
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(Color(hex: palette.accent))
                }
                Spacer()
                switch edit.state {
                case .applied:
                    HStack(spacing: 6) {
                        Label("Đã áp dụng", systemImage: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.green)
                        if edit.previousContent != nil || !edit.existedBeforeEdit {
                            Button {
                                aiService.revertAppliedEdit(
                                    messageID: messageID,
                                    editID: edit.id,
                                    restoreHandler: { rel, prev in
                                        workspace.applyAgentFileEdit(relativePath: rel, newContent: prev)
                                    },
                                    deleteHandler: { rel in
                                        let rootCanon = WorkspaceManager.canonicalPath(workspace.rootURL)
                                        let rootPrefix = rootCanon.hasSuffix("/") ? rootCanon : rootCanon + "/"
                                        let targetURL = workspace.rootURL.appendingPathComponent(rel)
                                        if WorkspaceManager.canonicalPath(targetURL).hasPrefix(rootPrefix) {
                                            workspace.deleteItem(at: targetURL)
                                        }
                                    }
                                )
                            } label: {
                                Text("Undo")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.22))
                                    .foregroundColor(.orange)
                                    .cornerRadius(4)
                            }
                        }
                    }
                case .rejected:
                    Label("Đã bỏ qua", systemImage: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                case .pending:
                    EmptyView()
                }
            }

            if !edit.isPartial && !edit.diffRows.isEmpty {
                // Numbered unified diff: which lines were removed (red) and added (green), with context.
                AgentDiffView(rows: edit.diffRows, palette: palette) { line in
                    openEditedFile(edit.relativePath, line: line)
                }
            } else {
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(edit.diffPreviewLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(
                                    line.hasPrefix("+") ? Color.green :
                                    (line.hasPrefix("-") ? Color.red : Color(hex: palette.gutterForeground))
                                )
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 150)
                .background(Color.black.opacity(0.28))
                .cornerRadius(6)
            }

            if edit.state == .pending && !edit.isPartial && edit.hunks.count > 1 {
                hunkList(messageID: messageID, edit: edit, palette: palette)
            }

            if edit.state == .pending && !edit.isPartial {
                HStack(spacing: 8) {
                    Button {
                        workspace.applyAgentFileEdit(relativePath: edit.relativePath, newContent: edit.newContent)
                        aiService.markEditState(messageID: messageID, editID: edit.id, newState: .applied)
                    } label: {
                        Label("Accept & Save", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.85))
                            .foregroundColor(.black)
                            .cornerRadius(6)
                    }

                    Button {
                        aiService.markEditState(messageID: messageID, editID: edit.id, newState: .rejected)
                    } label: {
                        Label("Reject", systemImage: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.2))
                            .foregroundColor(.red)
                            .cornerRadius(6)
                    }
                }
            }
        }
        .padding(8)
        .background(Color(hex: palette.currentLineBackground))
        .cornerRadius(8)
    }

    /// Opens a file the agent changed and puts the cursor on `line` (1-based).
    private func openEditedFile(_ relativePath: String, line: Int?) {
        let url = workspace.rootURL.appendingPathComponent(relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        workspace.openFile(at: url)
        guard let line, line > 1,
              let tab = workspace.openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) else { return }
        let ns = tab.content as NSString
        var location = 0
        var current = 1
        while current < line, location < ns.length {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(range)
            current += 1
        }
        workspace.updateSelectionOnly(NSRange(location: min(location, ns.length), length: 0))
    }

    /// Accept/reject each independent change of a file separately.
    @ViewBuilder
    private func hunkList(messageID: UUID, edit: AgentProposedEdit, palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(preferences.tr("\(edit.hunks.count) thay đổi — chọn từng phần", "\(edit.hunks.count) changes — pick individually"))
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color(hex: palette.gutterForeground))
            ForEach(edit.hunks) { hunk in
                let accepted = edit.acceptedHunks.contains(hunk.id)
                let rejected = edit.rejectedHunks.contains(hunk.id)
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("L\(hunk.oldLine) · -\(hunk.removed.count) +\(hunk.added.count)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                        ForEach(Array(hunk.removed.prefix(3).enumerated()), id: \.offset) { _, line in
                            Text("- " + line).font(.system(size: 10, design: .monospaced)).foregroundColor(.red).lineLimit(1)
                        }
                        ForEach(Array(hunk.added.prefix(3).enumerated()), id: \.offset) { _, line in
                            Text("+ " + line).font(.system(size: 10, design: .monospaced)).foregroundColor(.green).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if accepted {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    } else if rejected {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    } else {
                        Button {
                            aiService.acceptHunk(messageID: messageID, editID: edit.id, hunkID: hunk.id) { rel, body in
                                workspace.applyAgentFileEdit(relativePath: rel, newContent: body)
                            }
                        } label: {
                            Image(systemName: "checkmark.circle").foregroundColor(.green)
                        }
                        Button {
                            aiService.rejectHunk(messageID: messageID, editID: edit.id, hunkID: hunk.id)
                        } label: {
                            Image(systemName: "xmark.circle").foregroundColor(.red)
                        }
                    }
                }
                .padding(6)
                .background(Color.black.opacity(0.2))
                .cornerRadius(6)
            }
        }
    }

    @ViewBuilder
    private func commandCard(messageID: UUID, command: AgentProposedCommand, palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "terminal.fill").foregroundColor(Color(hex: palette.accent))
                Text(command.command)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: palette.foreground))
                    .lineLimit(4)
                Spacer(minLength: 4)
                switch command.state {
                case .running:
                    ProgressView().scaleEffect(0.7)
                case .done:
                    let ok = (command.exitCode ?? -1) == 0 && !command.timedOut
                    Label(command.timedOut ? "timeout" : "exit \(command.exitCode ?? -1)", systemImage: ok ? "checkmark" : "exclamationmark.triangle")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(ok ? .green : .orange)
                case .rejected:
                    Label(preferences.tr("Đã bỏ qua", "Skipped"), systemImage: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                case .pending:
                    EmptyView()
                }
            }
            if !command.output.isEmpty {
                AgentCommandOutput(output: command.output,
                                   failed: command.state == .done && ((command.exitCode ?? -1) != 0 || command.timedOut),
                                   palette: palette)
            }
            if command.state == .pending {
                if aiService.browsedThisRequest, command.reachesNetwork, !command.isRisky {
                    Label(preferences.tr("Agent vừa đọc nội dung web: kiểm tra lệnh dùng mạng này trước khi chạy", "The agent just read web content: check this network command before running it"), systemImage: "hand.raised.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.orange)
                }
                if command.isRisky {
                    Label(preferences.tr("Lệnh có thể xóa dữ liệu — hãy kiểm tra kỹ", "Potentially destructive — review carefully"), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.orange)
                }
                HStack(spacing: 8) {
                    Button {
                        Task { await aiService.runCommand(messageID: messageID, commandID: command.id) }
                    } label: {
                        Label(preferences.tr("Chạy trong Alpine", "Run in Alpine"), systemImage: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.green.opacity(0.85))
                            .foregroundColor(.black)
                            .cornerRadius(6)
                    }
                    Button {
                        aiService.rejectCommand(messageID: messageID, commandID: command.id)
                    } label: {
                        Label(preferences.tr("Bỏ qua", "Skip"), systemImage: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.2))
                            .foregroundColor(.red)
                            .cornerRadius(6)
                    }
                }
            }
        }
        .padding(8)
        .background(Color(hex: palette.currentLineBackground))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func browserButton(_ calls: [AgentToolCall], palette: IDEColorPalette) -> some View {
        let call = calls.last { $0.name == "browse" }
        let address = call.map { Self.activity(for: $0).detail } ?? ""
        Button {
            showBrowser = true
        } label: {
            HStack(spacing: 8) {
                if call?.state == .done, let picture = browser.thumbnail, browser.address.contains(URL(string: address)?.host ?? address) {
                    Image(uiImage: picture)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 44, alignment: .top)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                Label(preferences.tr("Mở trình duyệt của agent", "Open the agent's browser"), systemImage: "safari")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(Color(hex: palette.accent))
            }
        }
        .buttonStyle(.plain)
    }

    private func stopCurrent() {
        if claudeActive, let ssh = claudeHost {
            Task { await claude.stop(ssh: ssh) }
        } else {
            aiService.stopGenerating()
        }
    }

    /// `/fix`, `/ui`… are local skills; Claude Code would treat them as its own slash commands, so expand them first.
    private func expandSkills(in text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return trimmed }
        let command = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard let skill = aiService.allSkills.first(where: { $0.slashCommand == command.lowercased() }) else { return trimmed }
        let rest = String(trimmed.dropFirst(command.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? skill.instruction : skill.instruction + "\n\n" + rest
    }

    /// Adds the editor context (open file, selection) in front of the prompt for Claude Code.
    private func claudePrompt(_ text: String) -> String {
        var parts: [String] = []
        // First prompt of a conversation: tell Claude where it runs, so it skips commands that cannot work here.
        if claudeVMActive, claude.messages.isEmpty {
            let alpine = AlpineRuntimeService.shared
            let distro = VirtualMachineService.shared.terminalDistro
            var env = "Môi trường (Cityiscoding tự phát hiện): \(distro.name) aarch64 trong máy ảo QEMU trên iPhone/iPad (CPU giả lập, chậm hơn PC nhiều lần), root, \(distro.packageManager)/npm/pip/git dùng được. Dự án là /root/<tên> (~ = Tệp Cityiscoding/root, chia sẻ trực tiếp với app). Không có GUI/X11, Docker, KVM, công cụ iOS/Xcode: đừng thử các lệnh đó."
            let tools = alpine.environmentSummary.split(separator: "\n").filter { $0.contains(" kernel ") || $0.hasPrefix("tools:") || $0.hasPrefix("versions:") || $0.hasPrefix("network:") }
            if !tools.isEmpty { env += "\n" + tools.joined(separator: "\n") }
            parts.append(env)
        }
        let expanded = expandSkills(in: text)
        // Claude Code's own slash commands, skills and custom commands must reach it unchanged (first thing in -p).
        if expanded.hasPrefix("/") { return expanded }
        if claude.messages.isEmpty {
            parts.append("Cityiscoding giữ bản đồ dự án ở .cityiscoding/PROJECT_MAP.md (tự cập nhật: file + symbol) và bộ nhớ dự án ở .cityiscoding/agent-memory.md: đọc chúng trước khi dò cả cây thư mục.")
            // Work done by another model in the API agent chat (switching agents keeps the context).
            let log = AgentMemoryStore.workLog(aiService.messages)
            let digest = AgentMemoryStore.olderTurnsDigest(aiService.messages, keepRecent: 0, maxChars: 1800)
            if !log.isEmpty || !digest.isEmpty {
                parts.append("Trước đó trong Cityiscoding (model khác) đã làm:\n" + [digest, log].filter { !$0.isEmpty }.joined(separator: "\n"))
            }
        }
        // Matching skills Claude Code does not find by itself (other agents' project folders, the app's own, the
        // stack's auto skills; personal skills until they are linked in the VM, or on an SSH server).
        let picked = skillLibrary.relevant(for: text)
        for skill in picked where !skillLibrary.claudeCodeReads(skill, vm: claudeVMActive) {
            parts.append("Skill /\(skill.name) (\(skill.source)) phù hợp yêu cầu này, hãy làm theo:\n" + String(skill.body.prefix(4000)))
        }
        if let extra = skillLibrary.stackSkill(for: text, excluding: picked), !skillLibrary.claudeCodeReads(extra, vm: claudeVMActive) {
            parts.append("Skill /\(extra.name) dành cho stack của dự án (trích): làm theo khi sửa code thuộc stack này:\n" + String(extra.body.prefix(1500)))
        }
        if claude.messages.isEmpty, !skillLibrary.stack.isEmpty {
            parts.append("Stack dự án (Cityiscoding tự nhận diện từ manifest): " + skillLibrary.stack.joined(separator: ", "))
        }
        for other in AgentMemoryStore.mentionedSessions(in: text, sessions: aiService.sessions, excluding: nil) {
            parts.append("Phiên @chat:\(AgentMemoryStore.slug(other.title)):\n" + AgentMemoryStore.sessionDigest(other))
        }
        if let active = workspace.activeTab {
            parts.append("File đang mở trong editor: " + workspace.relativePath(for: active.fileURL))
        }
        if let snippet = workspace.selectedSnippetInActiveTab() {
            parts.append("Đoạn đang chọn:\n```\n" + snippet + "\n```")
        }
        if claudeVMActive, let terminal = AlpineTerminalManager.shared.selectedSession {
            let tail = terminal.transcriptTail(maxLines: 40, maxChars: 3000)
            if !tail.isEmpty { parts.append("Output mới nhất của tab terminal “\(terminal.title)”:\n```\n" + tail + "\n```") }
        }
        parts.append(expanded)
        return parts.joined(separator: "\n\n")
    }

    private func submitPrompt(_ text: String, images: [AIAttachmentImage] = []) {
        if claudeActive, let ssh = claudeHost {
            if claudeVMActive { claudeVM.workingDirectory = AlpineRuntimeService.shared.guestPath(for: workspace.rootURL) }
            attachmentNotice = images.isEmpty ? nil : preferences.tr("Claude Code (tài khoản) chưa nhận ảnh đính kèm.", "Claude Code (account) does not take image attachments yet.")
            let root = workspace.rootURL
            let activeFile = workspace.activeTab.map { workspace.relativePath(for: $0.fileURL) }
            let vm = claudeVMActive
            Task {
                // Personal skills linked into Claude Code's folders first, so the prompt only carries the others.
                if vm { await skillLibrary.syncAgents() }
                let prompt = claudePrompt(text)
                await ProjectMapService.shared.ensureFresh(root: root)
                await ruleLibrary.reload(projectRoot: root)
                var rules = ruleLibrary.selection(files: activeFile.map { [$0] } ?? [], request: text, role: aiService.roleName)
                // Claude Code reads CLAUDE.md and .claude/ itself (not Cityiscoding's global copy over SSH).
                rules.applied.removeAll { $0.rule.readByClaude && $0.rule.scope == .project }
                rules.available.removeAll { $0.readByClaude && $0.scope == .project }
                // The VM's Claude Code runs graphify itself: give it the graph's nodes for this request and the commands.
                let graph = claudeVMActive ? ProjectMapService.shared.graphSection(for: text) : ""
                // The app's skills and features (quick commands, other agents' skills, graphify, auto skills, rules):
                // Claude Code only sees its own .claude folders, and answered "1 skill: /find-skills".
                let quick = aiService.allSkills.map { "\($0.slashCommand) (\($0.title))" }
                var skillInfo = skillLibrary.compactIndex(quickCommands: quick, bytes: 2400)
                if AgentSkillLibrary.asksAboutSkills(text) {
                    let full = skillLibrary.promptSection(for: text, explicit: [])
                    if !full.isEmpty { skillInfo += "\n\n" + String(full.prefix(12_000)) }
                }
                let block = [AgentRules.render(rules, bytes: 24_000), skillInfo, graph].filter { !$0.isEmpty }.joined(separator: "\n\n")
                let note = rules.labels.isEmpty ? "" : "📋 " + preferences.tr("Kèm theo: ", "Attached: ") + rules.labels.joined(separator: ", ")
                await claude.send(prompt, display: text, rules: block, rulesNote: note, ssh: ssh)
            }
            return
        }
        let activePath = workspace.activeTab.map { workspace.relativePath(for: $0.fileURL) }
        let activeCode = workspace.activeTab?.content
        let snippet = workspace.selectedSnippetInActiveTab()
        let tree = workspace.workspaceSummaryTree()
        let lastOut = runner.consoleOutput

        let diagText: String = {
            guard let intel = intelligence, !intel.diagnostics.isEmpty else { return "" }
            return intel.diagnostics.prefix(20).map { "Line \($0.line) [\($0.severity)]: \($0.message)" }.joined(separator: "\n")
        }()

        let gitText: String = {
            guard let git = gitService, !git.changedFiles.isEmpty else { return "" }
            return "Branch: \(git.currentBranch)\n" + git.changedFiles.prefix(15).map { "[\($0.statusBadge)] \($0.relativePath) (+\($0.addedLines)/-\($0.removedLines))" }.joined(separator: "\n")
        }()

        Task {
            await aiService.sendPrompt(
                userPrompt: text,
                workspaceTree: tree,
                activeFilePath: activePath,
                activeFileContent: activeCode,
                selectedSnippet: snippet,
                lastConsoleOutput: lastOut,
                attachedImages: images,
                diagnosticsSummary: diagText,
                gitDiffSummary: gitText,
                existingFileReader: { relPath in
                    if relPath.hasPrefix("@find:") {
                        let query = String(relPath.dropFirst("@find:".count))
                        let result = AgentTools.findFiles(query, in: workspace.rootURL, limit: 12)
                        return result.hasPrefix("Không tìm thấy") ? nil : result
                    }
                    guard WorkspaceManager.isSafeRelativeSyncPath(relPath) else { return nil }
                    let clean = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                    let url = workspace.rootURL.appendingPathComponent(clean)
                    let canonRoot = WorkspaceManager.canonicalPath(workspace.rootURL)
                    let canonTarget = WorkspaceManager.canonicalPath(url)
                    guard canonTarget == canonRoot || canonTarget.hasPrefix(canonRoot + "/") else { return nil }
                    if let tab = workspace.openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) {
                        return tab.content
                    }
                    return try? String(contentsOf: url, encoding: .utf8)
                }
            )
        }
    }
}

/// ▲▼ / ↵ from a hardware keyboard while the `/` or `@` list is open (iOS 17+; the on-screen ▲▼↵ buttons work everywhere).
/// Scroll bookkeeping that must not redraw the panel while it changes.
/// Only a reply's first chunk is a scroll-memory row (its id is the turn's).
private struct TrackFirstChunk: ViewModifier {
    let first: Bool
    let id: UUID
    let space: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if first { content.trackChatRow(id, space: space) } else { content }
    }
}

private final class ChatScrollBox {
    var chat = ""
    var height: CGFloat = 0
    /// False while the saved position is being restored.
    var ready = false
    /// Last time the reader's finger (or the fling after it) moved the chat.
    var lastUserScroll = Date.distantPast
    /// The reader is scrolling: the streamed output must not pull the chat back to the bottom under their finger.
    /// Claude's runs change `claude.messages` many times a second, and each change jumped to the end before a drag
    /// got the 60 points that turn following off, so the history could not be scrolled during a run.
    var userScrolling: Bool { Date().timeIntervalSince(lastUserScroll) < 1.2 }
}

private struct ArrowKeySelection: ViewModifier {
    let active: Bool
    let move: (Int) -> Void
    let accept: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .onKeyPress(.upArrow) {
                    guard active else { return .ignored }
                    move(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard active else { return .ignored }
                    move(1)
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard active else { return .ignored }
                    accept()
                    return .handled
                }
        } else {
            content
        }
    }
}
