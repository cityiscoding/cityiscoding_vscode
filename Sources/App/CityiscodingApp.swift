import SwiftUI
import UIKit
import AVFoundation
import Runestone

public enum MarkdownDisplayMode: String, CaseIterable, Identifiable {
    case editor = "Code"
    case split = "Split"
    case preview = "Preview"

    public var id: String { rawValue }
}

/// iOS wakes or relaunches the app for its background download session (VM images, `BackgroundPieceService`).
@MainActor
final class CityiscodingAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundPieceService.identifier else {
            completionHandler()
            return
        }
        // Opens the VM storage folder (a folder picked in Files needs its security scope) before pieces are written.
        _ = VirtualMachineService.shared
        AppDiagnosticLog.shared.record("download", "woken by iOS for finished background pieces")
        BackgroundPieceService.shared.handleEvents(completion: completionHandler)
    }
}

@main
struct CityiscodingApp: App {
    @UIApplicationDelegateAdaptor(CityiscodingAppDelegate.self) private var appDelegate

    init() {
        LaunchTiming.appInitStarted()
        // A write to a socket or pipe whose reader is gone (a closed connection, the output a debugger opened when it
        // launched the app) returns EPIPE instead of ending the app. QEMU's own startup (os-posix.c) does the same.
        signal(SIGPIPE, SIG_IGN)
        AppDiagnosticLog.shared.start()
        AppDiagnosticLog.shared.record("app", "launch")
        AppHealthMonitor.shared.start()
        let migration = Date()
        AlpineStorageBootstrap.migrateIfNeeded()
        LaunchTiming.step("storage migration", since: migration)
        FilePickerFix.install()
        Task { @MainActor in
            // Pieces of a VM image iOS kept downloading while the app was away: collected once the VM storage folder
            // (maybe a security-scoped folder from Files) is open.
            _ = VirtualMachineService.shared
            BackgroundPieceService.shared.activateIfPending()
            TerminalTrackpad.install()
            JITStatusService.shared.start()
            AppPiPService.shared.start()
        }
    }

    @StateObject private var preferences = EditorPreferences()
    @StateObject private var workspace = WorkspaceManager()
    @StateObject private var liveServer = LiveServerService()
    @StateObject private var runner = CodeRunnerService()
    @StateObject private var aiService = AIAgentService()
    @StateObject private var gitService = GitService()
    @StateObject private var sshService = SSHWorkspaceService()
    @StateObject private var extStore = ExtensionStoreService()
    @StateObject private var intelligence = CodeIntelligenceService()
    @StateObject private var timelineService = FileTimelineAndArchiveService.shared
    @StateObject private var theosService = TheosBuildService()
    @StateObject private var xtoolService = XtoolBuildService()
    @StateObject private var daemonService = LocalDaemonService()
    @StateObject private var pcSyncService = PCSyncService()
    @StateObject private var extensionManager = ExtensionManagerService()

    var body: some Scene {
        WindowGroup {
            MainIDEWorkspaceView(
                preferences: preferences,
                workspace: workspace,
                liveServer: liveServer,
                runner: runner,
                aiService: aiService,
                gitService: gitService,
                sshService: sshService,
                extStore: extStore,
                intelligence: intelligence,
                timelineService: timelineService,
                theosService: theosService,
                xtoolService: xtoolService,
                daemonService: daemonService,
                pcSyncService: pcSyncService,
                extensionManager: extensionManager
            )
            .preferredColorScheme(preferences.activePalette.isDark ? .dark : .light)
            .environment(\.locale, Locale(identifier: preferences.appLanguage.localeIdentifier))
            .overlay(alignment: .top) { JITBannerOverlay(preferences: preferences) }
            .modifier(VMSetupGate(preferences: preferences))
        }
    }
}

public struct MainIDEWorkspaceView: View {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var liveServer: LiveServerService
    /// Observed only by the Run button below (`ObservedRunLabel`): its console output streams in many times a second
    /// and redrew the whole IDE each time.
    let runner: CodeRunnerService
    /// Not observed here: this view reads none of its state, and observing it redrew the whole IDE for every chunk
    /// of a streamed answer. The agent panel, the console and the sheets observe it themselves.
    let aiService: AIAgentService
    @ObservedObject var gitService: GitService
    @ObservedObject var sshService: SSHWorkspaceService
    @ObservedObject var extStore: ExtensionStoreService
    @ObservedObject var intelligence: CodeIntelligenceService
    let timelineService: FileTimelineAndArchiveService
    @ObservedObject var theosService: TheosBuildService
    @ObservedObject var xtoolService: XtoolBuildService
    let daemonService: LocalDaemonService
    @ObservedObject var pcSyncService: PCSyncService
    @ObservedObject var extensionManager: ExtensionManagerService
    @ObservedObject private var githubAuth = GitHubAccountService.shared
    @ObservedObject private var terminalFocus = TerminalKeyboardFocus.shared

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Which sidebar view the activity bar opened (Explorer / Search / Source Control).
    @State private var explorerActivity: SidebarActivityTab = .explorer

    @State private var showLeftExplorer: Bool = false
    @State private var showRightAIPanel: Bool = false
    @State private var showBottomPanel: Bool = false
    @State private var bottomTab: BottomPanelTab = .terminal
    @State private var bottomDetent: BottomPanelDetent = .half
    @State private var showSettingsSheet: Bool = false
    @State private var didInitialVMOpen = false
    @State private var startupDesktop: VirtualMachineConfig?
    @State private var showCommandPalette: Bool = false
    @State private var showSymbolOutlineSheet: Bool = false
    @State private var showLanguagePickerSheet: Bool = false
    @State private var showTimelineSheet: Bool = false
    @State private var showThemeStudioDirect: Bool = false
    @State private var showTheosBuilderSheet: Bool = false
    @State private var showXtoolBuilderSheet: Bool = false
    @State private var showSSHQuickSheet: Bool = false
    @State private var showDaemonManagerSheet: Bool = false
    @State private var showPCSyncSheet: Bool = false
    @State private var showExtensionsSheet: Bool = false
    /// Extension activity-bar buttons (re-read when extensions change).
    @State private var activityContainers: [ExtensionActivityContainer] = []
    /// Right panel tab: nil = Agent, otherwise an extension container id (Cursor-style secondary side bar).
    @State private var rightSidebarSelection: String? = nil
    @State private var activityTreeTarget: ActivityTreeTarget?
    @State private var showClaudeCodeSheet: Bool = false
    @State private var showLiveShareSheet: Bool = false
    @State private var showPowerToolsSheet: Bool = false
    @State private var showOpenFolderHubSheet: Bool = false
    @State private var showGitHubSheet: Bool = false
    @State private var githubSheetInitialTab: Int = 0

    @State private var isFullScreenZenMode: Bool = false
    @State private var isEditorKeyboardActive: Bool = false
    @State private var pendingSaveSideEffectTask: Task<Void, Never>? = nil
    @State private var pendingSavedTabs: [URL: String] = [:]
    @State private var findAdvanceMinLocation: Int? = nil

    @State private var markdownMode: MarkdownDisplayMode = .editor
    @State private var toggleCommentToken: Int = 0
    @State private var completionRequest: CompletionReplacementRequest? = nil
    @State private var jumpRequest: JumpToLineRequest? = nil
    @State private var selectRangeRequest: SelectRangeRequest? = nil
    @State private var quickActionRequest: EditorQuickActionRequest? = nil
    @State private var showQuickNewFileAlert: Bool = false
    @State private var quickNewFileName: String = ""
    @State private var showInlineFindBar: Bool = false
    /// What Run can do with the open file (refreshed when the tab changes); the first one is the tap action.
    @State private var runPlans: [RunPlan] = []
    @State private var runSessionID: UUID?
    @State private var showReplaceRow: Bool = false
    @State private var findQuery: String = ""
    @State private var replaceQuery: String = ""
    @State private var findCaseSensitive: Bool = false
    @State private var findMatchRanges: [NSRange] = []
    @State private var currentFindMatchIndex: Int = 0
    @State private var showGoToLineAlert: Bool = false
    @State private var goToLineInput: String = ""

    // Resizable Split View States (Editor/Markdown Split, Bottom Panel Height, Right AI Agent Width)
    @State private var editorSplitRatio: CGFloat = 0.50
    @State private var dragStartEditorSplitRatio: CGFloat? = nil
    @State private var customBottomPanelHeight: CGFloat? = {
        let v = UserDefaults.standard.double(forKey: "3012.ui.bottomPanelHeight")
        return v > 80 ? v : nil
    }()
    @State private var dragStartBottomHeight: CGFloat? = nil
    @State private var rightAIPanelRatio: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "3012.ui.rightAIPanelRatio")
        return (v >= 0.22 && v <= 0.72) ? v : 0.38
    }()
    @State private var dragStartRightAIWidth: CGFloat? = nil
    /// The window's content size, for what is laid out outside its GeometryReader.
    @State private var windowSize: CGSize = .zero
    /// The explorer sits beside the editor on wide windows (Cursor / VS Code); off = always a drawer.
    @AppStorage("3012.layout.dockExplorer") private var dockExplorer = true
    @State private var explorerPreferredWidth: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "3012.layout.explorerWidth")
        return v >= Double(IDELayoutPlan.explorerMinWidth) ? CGFloat(v) : IDELayoutPlan.explorerDefaultWidth
    }()
    @State private var dragStartExplorerWidth: CGFloat? = nil
    /// The window was wide enough to dock the explorer (see the rotation handling on `windowSize`).
    @State private var windowWasWide = false

    public var body: some View {
        let palette = preferences.activePalette

        ZStack {
            Color(hex: palette.editorBackground)
                .ignoresSafeArea()

            // Hidden Hardware Bluetooth / Magic Keyboard Shortcuts Responder
            hardwareKeyboardShortcutsHost

            GeometryReader { geo in
                let isWideLayout = geo.size.width >= 680
                let plan = layoutPlan(geo.size)

                ZStack(alignment: .topTrailing) {
                    VStack(spacing: 0) {
                        if !isFullScreenZenMode {
                            // 1. Ultra-Slim Top Header Bar (Responsive down to 320pt iPad Slide Over & 375pt iPhone 7/8)
                            // (steps aside while typing in the terminal on a short screen, e.g. landscape iPhone)
                            // (and, on a phone, while typing code: the tab strip keeps Run and "done")
                            if !editorTakesOver, !(terminalTakesOver && geo.size.height < 460) {
                                topHeaderBar(palette: palette, containerWidth: geo.size.width)
                            }

                            // 2. Dedicated VS Code File Tab Bar Row (Newest on Left -> Older pushed Right)
                            if !terminalTakesOver, !workspace.openTabs.isEmpty || !extensionManager.webviewPanels.isEmpty {
                                openFilesTabStrip(palette: palette)
                            }

                            // 3. Slim 27pt Breadcrumb, Diagnostics, Quick Toggles & Markdown/Timeline Strip
                            if !terminalTakesOver, extensionManager.activeWebviewPanel == nil, let activeTab = workspace.activeTab {
                                if !editorTakesOver { editorSubToolbar(activeTab: activeTab, palette: palette) }
                                if showInlineFindBar {
                                    inlineFindReplaceBar(activeTab: activeTab, palette: palette)
                                }
                            }
                        }

                        // 4. Central Workspace Area (Editor / Markdown Preview + Optional Side-by-Side Agent)
                        HStack(spacing: 0) {
                            // VS Code activity rail (iPad, wide windows, any phone in landscape)
                            if !isFullScreenZenMode && plan.usesRail {
                                activityBar(vertical: true, palette: palette)
                            }
                            // Explorer beside the editor (wide windows): open files keep it open.
                            if !isFullScreenZenMode && plan.explorerDocks && showLeftExplorer {
                                explorerDrawer(docked: true, canDock: true)
                                    .frame(width: plan.explorerWidth)
                                    .transition(.move(edge: .leading).combined(with: .opacity))
                                explorerResizeHandle(plan: plan, palette: palette)
                            }
                            VStack(spacing: 0) {
                                Group {
                                    if let webviewPanel = extensionManager.activeWebviewPanel {
                                        // UI of a VS Code extension (webview tab)
                                        ExtensionWebviewTabView(panel: webviewPanel, palette: palette)
                                    } else if let activeTab = workspace.activeTab {
                                        centralEditorAndPreviewArea(activeTab: activeTab, palette: palette, isWide: isWideLayout)
                                    } else {
                                        emptyEditorPlaceholder(palette: palette)
                                    }
                                }
                                // Kept alive (editor state, webview) but collapsed while the terminal has the keyboard.
                                // minHeight 0 as well: with only maxHeight the frame kept the view's own minimum, and a
                                // ~35 pt strip of the welcome screen stayed above the terminal (iPhone, 2026-12-09).
                                .frame(minHeight: terminalTakesOver ? 0 : nil, maxHeight: terminalTakesOver ? 0 : .infinity)
                                .clipped()
                                .allowsHitTesting(!terminalTakesOver)

                                if !isFullScreenZenMode && showBottomPanel && !editorTakesOver {
                                    bottomSplitSection(totalHeight: geo.size.height, palette: palette)
                                }
                            }

                            // Side-by-side Coding Agent Panel when the editor keeps its minimum width beside it
                            if !isFullScreenZenMode && plan.agentSideBySide {
                                rightAISplitSection(totalWidth: geo.size.width, maxWidth: plan.agentWidth, palette: palette)
                            }
                        }

                        if !isFullScreenZenMode && plan.showsStatusBar && !editorTakesOver && !terminalTakesOver {
                            statusBar(palette: palette)
                        }

                        // iPhone activity bar stays on screen with the software keyboard (GeometryReader does not
                        // shrink for it). Compact while the keyboard is up; hide-keyboard lives on the bar (and on the
                        // terminal's key row, which is why the bar steps aside while the terminal takes over).
                        // The keyboard's frame includes the bottom safe area the GeometryReader already keeps clear:
                        // padding by the whole height left an empty 34 pt band above the keys.
                        let keyboardSpace = max(0, terminalFocus.keyboardHeight - geo.safeAreaInsets.bottom)
                        if editorTakesOver || terminalTakesOver {
                            // Only the keyboard's space: the code or the terminal output stays visible above it. The
                            // terminal's key row has its own hide-keyboard key, so the activity bar steps aside too.
                            Color.clear.frame(height: keyboardSpace)
                        } else if !isFullScreenZenMode && !plan.usesRail {
                            activityBar(
                                vertical: false,
                                palette: palette,
                                compact: terminalFocus.keyboardHeight > 1,
                                showHideKeyboard: terminalFocus.keyboardHeight > 1
                            )
                            .padding(.bottom, keyboardSpace)
                        }
                    }
                    .background(Color(hex: palette.editorBackground))
                    .background(
                        // Ctrl+` toggles the terminal like VS Code (hardware keyboard).
                        Button("") { handleActivity(.terminal) }
                            .keyboardShortcut("`", modifiers: .control)
                            .opacity(0)
                            .accessibilityHidden(true)
                    )

                    // Subtle Floating Button to Exit Full-Screen Zen Mode
                    if isFullScreenZenMode {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isFullScreenZenMode = false
                            }
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(Color(hex: palette.accent))
                                .padding(8)
                                .background(Color(hex: palette.headerBackground).opacity(0.88))
                                .clipShape(Circle())
                                .overlay(
                                    Circle().stroke(Color(hex: palette.accent).opacity(0.35), lineWidth: 1)
                                )
                        }
                        .padding(.top, 8)
                        .padding(.trailing, 10)
                        .zIndex(9)
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 22, coordinateSpace: .local)
                        .onEnded { value in
                            guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                            if value.startLocation.x < 24 && value.translation.width > 55 {
                                withAnimation(IDEMotion.panel) {
                                    showLeftExplorer = true
                                }
                            } else if value.startLocation.x > geo.size.width - 24 && value.translation.width < -55 {
                                withAnimation(IDEMotion.panel) {
                                    showRightAIPanel = true
                                }
                            }
                        }
                )
                // Rotation, Split View and Stage Manager resizes re-plan the panels (see windowSize's onChange).
                .onAppear { windowSize = geo.size }
                .onChange(of: geo.size) { windowSize = $0 }
            }
            .ignoresSafeArea(
                .container,
                edges: (!isFullScreenZenMode && (showBottomPanel || !layoutPlan(windowSize).usesRail)) ? [] : .bottom
            )
            // Keyboard space is laid out by hand (activity bar padding / editor spacer).
            .ignoresSafeArea(.keyboard, edges: .bottom)

            // Portrait Overlay Drawers Layer (Respects Safe Area & Keyboard)
            GeometryReader { overlayGeo in
                let plan = layoutPlan(overlayGeo.size)
                let floatingExplorer = showLeftExplorer && (isFullScreenZenMode || !plan.explorerDocks)
                let floatingAgent = showRightAIPanel && (isFullScreenZenMode || !plan.agentSideBySide)

                ZStack(alignment: .leading) {
                    // Dimming backdrop behind a drawer (docked panels have none)
                    if floatingExplorer || floatingAgent {
                        Color.black.opacity(0.42)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    if floatingExplorer { showLeftExplorer = false }
                                    if floatingAgent { showRightAIPanel = false }
                                }
                            }
                    }

                    // Full 5-Tab VS Code Activity Sidebar Drawer (Explorer, Search, Git, SSH/SFTP, OpenVSX)
                    if floatingExplorer {
                        explorerDrawer(docked: false, canDock: plan.explorerDocks || overlayGeo.size.width >= IDELayoutPlan.dockMinWidth)
                        .frame(width: min(overlayGeo.size.width * 0.86, 350))
                        .transition(.move(edge: .leading))
                        .zIndex(10)
                    }

                    // Right Coding Agent Drawer (Portrait Overlay mode)
                    if floatingAgent {
                        HStack(spacing: 0) {
                            Spacer()
                            rightSecondarySidebar(palette: preferences.activePalette)
                            .frame(width: min(overlayGeo.size.width * 0.88, 360))
                            .shadow(color: .black.opacity(0.45), radius: 14, x: -4, y: 0)
                        }
                        .transition(.move(edge: .trailing))
                        .zIndex(11)
                    }
                }
            }
        }
        .onChange(of: windowSize) { size in
            // Rotating to a window too narrow to dock: the docked explorer would now cover the editor, so it closes.
            let wide = size.width >= IDELayoutPlan.dockMinWidth
            if windowWasWide && !wide && dockExplorer && showLeftExplorer {
                withAnimation(IDEMotion.panel) { showLeftExplorer = false }
            }
            windowWasWide = wide
        }
        .onAppear {
            LaunchTiming.firstScreenAppeared()
            workspace.onFileSavedOrChanged = { [weak liveServer] in
                liveServer?.notifyFileChanged()
            }
            workspace.onAnyTabSavedWithURL = { fileURL, updatedText in
                scheduleDebouncedSaveSideEffects(fileURL: fileURL, content: updatedText)
            }
            pcSyncService.attachWorkspace(workspace)
            theosService.onOpenTerminalForLiveMake = {
                bottomTab = .terminal
                withAnimation { showBottomPanel = true }
            }
            theosService.onBeforeRemoteMake = {
                flushPendingSaveSideEffects()
            }
            sshService.refreshActiveMountedStatus(for: workspace.rootURL)
            CodespaceWorkspaceService.shared.attach(workspace)
            workspace.onWorkspaceMutation = { [weak pcSyncService, weak sshService, weak workspace] event in
                pcSyncService?.handleWorkspaceMutation(event)
                // A codespace's project sends the change to the codespace (no-op for other folders).
                CodespaceWorkspaceService.shared.handle(event, root: workspace?.rootURL)
                if case .upsertFile(let rel, let content) = event,
                   let root = workspace?.rootURL {
                    sshService?.syncSavedLocalMirrorIfNeeded(
                        localURL: root.appendingPathComponent(rel),
                        content: content
                    )
                }
            }
            pcSyncService.autoConnectIfConfigured()
            if !didInitialVMOpen {
                didInitialVMOpen = true
                // After the first screen is on display: booting the VM (and, on iOS 26, leaving for StikDebug)
                // while it was still being drawn kept the launch screen up.
                Task { @MainActor in
                    await LaunchTiming.untilActive()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    Self.preloadEngineIfCertain()
                    await openInitialVM()
                }
            }
            Task { @MainActor () -> Void in
                await gitService.refreshStatus(workspaceRoot: workspace.rootURL, sshService: sshService)
            }
            liveServer.start(
                serving: workspace.rootURL,
                keepAliveInBackground: false
            )
            intelligence.reindexWorkspaceFiles(workspace.flattenFiles(in: workspace.fileTree))
            refreshIntelligenceForActiveTab()
        }
        .fullScreenCover(item: $startupDesktop) { vm in
            VMDisplayScreen(machine: vm, preferences: preferences) { startupDesktop = nil }
        }
        .onReceive(VMGuestSetup.shared.$phase) { phase in
            guard phase == .done else { return }
            let vms = VirtualMachineService.shared
            guard let vm = vms.primary, vm.installed, vms.runningID == vm.id else { return }
            if let request = VMOpenRequest.load() {
                guard request.action == .install, request.target == vm.id else { return }
                VMOpenRequest.clear()
            }
            NotificationCenter.default.post(name: .vmTerminalReady, object: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vmTerminalReady)) { _ in
            showSettingsSheet = false
            bottomTab = .terminal
            withAnimation { showBottomPanel = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
            AppDiagnosticLog.shared.record("app", "terminate")
            AppDiagnosticLog.shared.endSession()
            AppDiagnosticLog.shared.flush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            AppDiagnosticLog.shared.record("app", "memory warning" + AppDiagnosticLog.memoryText(), level: "warning")
            // The warnings come in the background (Debug.txt, builds 31-33), where iOS ends apps for memory first:
            // give back what is cheap to rebuild; each is read or computed again when next needed.
            URLCache.shared.removeAllCachedResponses()
            ProjectMapService.shared.releaseMemory()
            AgentSkillLibrary.shared.releaseMemory()
            AgentDiffParseCache.removeAll()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                AppDiagnosticLog.shared.record("app", "caches released" + AppDiagnosticLog.memoryText())
            }
        }
        .onChange(of: sshService.isConnected) { connected in
            // Claude Code runs on the SSH host: read its status (and install it when missing) as soon as we connect.
            if connected {
                Task { await ClaudeCodeSSHService.shared.syncAfterConnect(ssh: sshService) }
            } else {
                ClaudeCodeSSHService.shared.connectionLost()
            }
        }
        .onChange(of: scenePhase) { newPhase in
            switch newPhase {
            case .active:
                LaunchTiming.becameActive(debuggerAttached: JITStatusService.shared.debuggerAttached)
                AppHealthMonitor.shared.sceneMoved(toForeground: true)
                // Not urgent: run once the return (from PiP, another app) has settled on screen, if still active.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard UIApplication.shared.applicationState == .active else { return }
                    pcSyncService.autoConnectIfConfigured()
                    // A codespace in use may have stopped, or changed, meanwhile.
                    CodespacesService.shared.appBecameActive()
                    CodespaceWorkspaceService.shared.appBecameActive()
                }
            case .inactive, .background:
                if newPhase == .background {
                    AppHealthMonitor.shared.sceneMoved(toForeground: false)
                    logBackgroundState()
                }
                // Never wait here: this runs inside SwiftUI's update (see AppDiagnosticLog.legacyMarker).
                AppDiagnosticLog.shared.flush(wait: false)
                flushPendingSaveSideEffects()
                if preferences.enableAutoSave {
                    workspace.saveAllTabs()
                }
            @unknown default:
                break
            }
        }
        .onChange(of: workspace.fileTree) { updatedTree in
            intelligence.reindexWorkspaceFiles(workspace.flattenFiles(in: updatedTree))
        }
        .onChange(of: workspace.rootURL) { newRoot in
            CodespaceWorkspaceService.shared.workspaceRootChanged(newRoot)
            liveServer.updateRootDirectory(newRoot)
            pcSyncService.handleWorkspaceRootChanged(to: newRoot)
            sshService.refreshActiveMountedStatus(for: newRoot)
            Task { @MainActor () -> Void in
                await gitService.refreshStatus(workspaceRoot: newRoot, sshService: sshService)
            }
            intelligence.reindexWorkspaceFiles(workspace.flattenFiles(in: workspace.fileTree))
            if workspace.activeTab?.language != .markdown {
                markdownMode = .editor
            }
            refreshIntelligenceForActiveTab()
        }
        .onChange(of: workspace.activeTabID) { _ in
            // Selecting/opening a file leaves the extension's webview tab.
            extensionManager.activeWebviewPanelID = nil
            flushPendingSaveSideEffects()
            intelligence.clearCompletions()
            if workspace.activeTab?.language != .markdown {
                markdownMode = .editor
            }
            if showInlineFindBar {
                recomputeFindMatches(jumpToFirst: false)
            }
            refreshIntelligenceForActiveTab()
        }
        .onChange(of: preferences.enableLiveDiagnostics) { enabled in
            if enabled {
                refreshIntelligenceForActiveTab()
            } else {
                intelligence.diagnostics = []
            }
        }
        .onChange(of: preferences.enableCodeCompletion) { enabled in
            if !enabled {
                intelligence.clearCompletions()
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsAndThemesSheet(
                preferences: preferences,
                liveServer: liveServer,
                runner: runner,
                daemonService: daemonService,
                onOpenDaemonManager: {
                    showDaemonManagerSheet = true
                }
            )
        }
        .sheet(isPresented: $showDaemonManagerSheet) {
            LocalDaemonManagerSheet(
                daemonService: daemonService,
                workspace: workspace,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showThemeStudioDirect) {
            ThemeStudioEditorSheet(preferences: preferences)
        }
        .sheet(isPresented: $showTheosBuilderSheet) {
            TheosBuilderSheet(
                theosService: theosService,
                workspace: workspace,
                sshService: sshService,
                runner: runner,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showXtoolBuilderSheet) {
            XtoolBuilderSheet(
                xtoolService: xtoolService,
                workspace: workspace,
                sshService: sshService,
                runner: runner,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showExtensionsSheet) {
            ExtensionsManagerSheet(manager: extensionManager, store: extStore, preferences: preferences, workspace: workspace)
        }
        .sheet(item: $activityTreeTarget) { target in
            ExtensionTreeViewSheet(ext: target.ext, view: target.view, manager: extensionManager, preferences: preferences)
        }
        .onReceive(extensionManager.$installed) { _ in
            activityContainers = extensionManager.loadActivityContainers()
        }
        .sheet(isPresented: $showClaudeCodeSheet) {
            ClaudeCodeSheet(sshService: sshService, workspace: workspace, preferences: preferences)
        }
        .onAppear {
            extensionManager.onFilesChanged = {
                workspace.reloadTree()
                workspace.reloadOpenTabsFromDisk()
            }
            extensionManager.onOpenFile = { url in
                extensionManager.activeWebviewPanelID = nil
                workspace.openFile(at: url)
            }
        }
        .task {
            // Newly released models and agent CLIs, in the background shortly after launch (AI settings › updates).
            AgentAutoUpdater.shared.agent = aiService
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await AgentAutoUpdater.shared.run()
        }
        .task {
            // Extensions the user marked "activate when the app starts" (their webview tabs open like in VS Code).
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            // Extension environment: report the latest stable VS Code API level (checked at most once a day).
            if await ExtensionEnvironmentUpdater.shared.refreshIfStaleChanged() {
                await extensionManager.reloadExtensions(nil)
            }
            // Installed extensions: newer Open VSX versions are installed automatically (once a day).
            await ExtensionMarketplaceService.shared.autoUpdateIfStale(manager: extensionManager, store: extStore, preferences: preferences)
            await extensionManager.autostartMarkedExtensions(activeFile: workspace.activeTab?.fileURL, workspaceRoot: workspace.rootURL)
        }
        .onReceive(NotificationCenter.default.publisher(for: .alpineStorageRelocated)) { note in
            if let old = note.userInfo?["oldProjects"] as? URL { workspace.relocateAfterStorageChange(oldProjects: old) }
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteSheet(
                workspace: workspace,
                preferences: preferences,
                commands: buildPaletteCommands()
            )
        }
        .sheet(isPresented: $showSymbolOutlineSheet) {
            if let activeTab = workspace.activeTab {
                SymbolOutlineSheet(
                    fileName: activeTab.title,
                    symbols: intelligence.symbols,
                    palette: palette,
                    onSelectLine: { line in
                        triggerJumpToLine(line)
                    }
                )
            } else {
                missingActiveFileSheetFallback(palette: palette) {
                    showSymbolOutlineSheet = false
                }
            }
        }
        .sheet(isPresented: $showLanguagePickerSheet) {
            if let activeTab = workspace.activeTab {
                LanguageModePickerSheet(
                    fileName: activeTab.title,
                    autoDetectedLanguage: CodeLanguage.detect(
                        from: activeTab.fileURL,
                        contentSample: String(activeTab.content.prefix(1200))
                    ),
                    currentOverride: activeTab.languageOverride,
                    palette: palette,
                    onSelectOverride: { overrideLang in
                        workspace.setLanguageOverrideForActiveTab(overrideLang)
                        refreshIntelligenceForActiveTab()
                    }
                )
            } else {
                missingActiveFileSheetFallback(palette: palette) {
                    showLanguagePickerSheet = false
                }
            }
        }
        .sheet(isPresented: $showTimelineSheet) {
            if let activeTab = workspace.activeTab {
                FileTimelineSheet(
                    fileURL: activeTab.fileURL,
                    currentContent: activeTab.content,
                    timelineService: timelineService,
                    onRestoreContent: { restored in
                        guard workspace.activeTab?.id == activeTab.id else { return }
                        let docLen = (activeTab.content as NSString).length
                        let nextToken = (completionRequest?.token ?? 0) + 1
                        completionRequest = CompletionReplacementRequest(
                            token: nextToken,
                            range: NSRange(location: 0, length: docLen),
                            replacement: restored,
                            cursorOffset: min(activeTab.selectedRangeLocation, (restored as NSString).length)
                        )
                        timelineService.recordSnapshot(for: activeTab.fileURL, content: restored, label: "Restored Snapshot")
                        refreshIntelligenceForActiveTab()
                    }
                )
            } else {
                missingActiveFileSheetFallback(palette: palette) {
                    showTimelineSheet = false
                }
            }
        }
        .onOpenURL { url in
            if githubAuth.handleIncomingURL(url) {
                githubSheetInitialTab = 0
                showGitHubSheet = true
                return
            }
            if url.scheme?.lowercased() == "3012sync" {
                if pcSyncService.applyPairingString(url.absoluteString) {
                    showPCSyncSheet = true
                }
                return
            }
            workspace.handleIncomingURL(url)
            liveServer.updateRootDirectory(workspace.rootURL)
        }
        .sheet(isPresented: $showPCSyncSheet) {
            PCSyncCompanionSheet(
                pcSync: pcSyncService,
                workspace: workspace,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showLiveShareSheet) {
            LiveServerShareSheet(
                liveServer: liveServer,
                workspace: workspace,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showPowerToolsSheet) {
            DeveloperPowerToolsSheet(
                workspace: workspace,
                runner: runner,
                sshService: sshService,
                preferences: preferences
            )
        }
        .sheet(isPresented: $showOpenFolderHubSheet) {
            OpenFolderHubSheet(
                workspace: workspace,
                onRequestReopenHub: {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        showOpenFolderHubSheet = true
                    }
                },
                onOpenGitHubRepos: {
                    githubSheetInitialTab = githubAuth.isSignedIn ? 1 : 0
                    showGitHubSheet = true
                }
            )
            .onDisappear {
                liveServer.updateRootDirectory(workspace.rootURL)
            }
        }
        .sheet(isPresented: $showGitHubSheet) {
            GitHubAccountAndReposSheet(
                githubAuth: githubAuth,
                gitService: gitService,
                workspace: workspace,
                liveServer: liveServer,
                preferences: preferences,
                initialTab: githubSheetInitialTab
            )
            .onDisappear {
                liveServer.updateRootDirectory(workspace.rootURL)
            }
        }
        // Agent commands that only work interactively (e.g. Claude Code's /agents) run in a new terminal tab.
        .onReceive(NotificationCenter.default.publisher(for: .cityiscodingRunInTerminal)) { note in
            guard let command = note.userInfo?["command"] as? String else { return }
            let cwd = (note.userInfo?["cwd"] as? String) ?? AlpineRuntimeService.shared.guestPath(for: workspace.rootURL)
            bottomTab = .terminal
            withAnimation { showBottomPanel = true }
            // "codespace": the tab is that codespace's terminal (named "title").
            AlpineTerminalManager.shared.runInNewTab(command, cwd: cwd, title: note.userInfo?["title"] as? String,
                                                     codespace: note.userInfo?["codespace"] as? String)
        }
        .onReceive(NotificationCenter.default.publisher(for: .cityiscodingShowTerminal)) { note in
            guard let id = note.userInfo?["terminal"] as? UUID else { return }
            AlpineTerminalManager.shared.selectedID = id
            bottomTab = .terminal
            withAnimation { showBottomPanel = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cityiscodingOpenCodespaceProject)) { note in
            guard let name = note.userInfo?["codespace"] as? String else { return }
            // The progress shows above the Explorer's file tree.
            explorerActivity = .explorer
            withAnimation(IDEMotion.panel) { showLeftExplorer = true }
            Task { @MainActor in
                let service = CodespacesService.shared
                if !service.codespaces.contains(where: { $0.name == name }) { await service.refresh() }
                guard let codespace = service.codespaces.first(where: { $0.name == name }),
                      let url = await CodespaceWorkspaceService.shared.prepareProject(codespace) else { return }
                workspace.switchWorkspaceFolder(to: url)
                liveServer.updateRootDirectory(workspace.rootURL)
            }
        }
        .sheet(isPresented: $showSSHQuickSheet) {
            SSHQuickTerminalSheet(
                sshService: sshService,
                workspace: workspace,
                theosService: theosService,
                runner: runner,
                preferences: preferences
            ) {
                bottomTab = .terminal
                withAnimation { showBottomPanel = true }
            }
        }
        .compatibleTextInputAlert(
            preferences.tr("Tạo File Mới", "New File"),
            isPresented: $showQuickNewFileAlert,
            text: $quickNewFileName,
            placeholder: preferences.tr("Tên file (vd: script.py)", "File name (e.g. script.py)"),
            confirmTitle: preferences.tr("Tạo", "Create"),
            cancelTitle: preferences.tr("Hủy", "Cancel"),
            onConfirm: {
                let name = quickNewFileName
                quickNewFileName = ""
                if let created = workspace.createFile(named: name) {
                    workspace.openFile(at: created)
                }
            }
        )
        .compatibleTextInputAlert(
            preferences.tr("Đi tới dòng (Go to Line)", "Go to Line"),
            isPresented: $showGoToLineAlert,
            text: $goToLineInput,
            placeholder: preferences.tr("Số dòng (vd: 42)", "Line number (e.g. 42)"),
            message: workspace.activeTab.map { tab in
                let totalLines = max(1, tab.content.reduce(1) { $1 == "\n" ? $0 + 1 : $0 })
                return preferences.tr("File hiện có \(totalLines) dòng.", "File has \(totalLines) lines.")
            },
            confirmTitle: preferences.tr("Đi tới", "Go"),
            cancelTitle: preferences.tr("Hủy", "Cancel"),
            keyboardType: .numberPad,
            onConfirm: {
                if let lineNum = Int(goToLineInput.trimmingCharacters(in: .whitespacesAndNewlines)), lineNum > 0 {
                    triggerJumpToLine(lineNum)
                }
                goToLineInput = ""
            }
        )
    }

    /// Loads the QEMU engine ahead of the VM start, only when the start will certainly use it: one process can hold
    /// just one of them, and the JIT engine is not certain until JIT is on (on iOS 26 not until StikDebug attaches).
    /// Called once the first screen is up: loading a framework of that size while it is built slowed it down.
    @MainActor
    private static func preloadEngineIfCertain() {
        let vms = VirtualMachineService.shared
        guard VMOpenRequest.load() == nil, let vm = vms.primary, vm.installed else { return }
        let interpreter = vms.plannedInterpreter(for: vm.architecture)
        let jit = JITStatusService.shared
        guard interpreter || jit.state == .entitled || (jit.isEnabled && !jit.usesScript) else { return }
        let arch = vm.architecture.rawValue
        Task.detached(priority: .utility) {
            try? QEMUEngine.shared.preload(arch: arch, interpreter: interpreter)
        }
    }

    @MainActor
    private func openInitialVM() async {
        let vms = VirtualMachineService.shared
        let runtime = AlpineRuntimeService.shared
        if let request = VMOpenRequest.load() {
            if let vm = vms.machines.first(where: { $0.id == request.target }),
               (request.action == .desktop ? vm.mode == .desktop : vm.mode == .terminal) {
                switch request.action {
                case .terminal, .install:
                    vms.primaryID = vm.id
                    if !vm.installed { VMGuestSetup.shared.install(vm) }
                    else {
                        bottomTab = .terminal
                        showBottomPanel = true
                        if await runtime.prepare(), vms.primaryID == vm.id,
                           vms.runningID == vm.id, VMOpenRequest.load() == request {
                            VMOpenRequest.clear()
                            NotificationCenter.default.post(name: .vmTerminalReady, object: nil)
                        }
                    }
                case .desktop:
                    if VMGuestSetup.canAutoInstallDesktop(vm) {
                        VMOpenRequest.clear()
                        if await VMGuestSetup.shared.installDesktop(vm) { startupDesktop = vm }
                        return
                    }
                    do {
                        try await vms.start(vm, bootInstaller: !vm.installed)
                        guard VMOpenRequest.load() == request, vms.runningID == vm.id else { return }
                        VMOpenRequest.clear()
                        startupDesktop = vm
                    } catch { vms.lastError = error.localizedDescription }
                }
                return
            }
            VMOpenRequest.clear()
            vms.lastError = "Pending VM request was invalid or its target no longer exists."
        }
        if !runtime.usesVM {
            if await runtime.prepare(), VMOpenRequest.load() == nil {
                NotificationCenter.default.post(name: .vmTerminalReady, object: nil)
            }
            return
        }
        guard let vm = vms.primary, vm.installed else { return }
        bottomTab = .terminal
        showBottomPanel = true
        if await runtime.prepare(), vms.primaryID == vm.id, vms.runningID == vm.id,
           VMOpenRequest.load() == nil {
            NotificationCenter.default.post(name: .vmTerminalReady, object: nil)
        }
    }

    // MARK: - Central Editor + Floating Live Autocomplete + Markdown/Mermaid View
    @ViewBuilder
    private func centralEditorAndPreviewArea(activeTab: OpenTab, palette: IDEColorPalette, isWide: Bool) -> some View {
        let showMarkdownSplit = (activeTab.language == .markdown && markdownMode == .split)
        let showMarkdownOnly = (activeTab.language == .markdown && markdownMode == .preview)
        let markdownBaseDir = activeTab.fileURL.deletingLastPathComponent()

        if showMarkdownOnly {
            MarkdownMermaidPreviewView(markdown: activeTab.content, palette: palette, baseDirectoryURL: markdownBaseDir)
        } else if showMarkdownSplit {
            GeometryReader { splitGeo in
                if isWide {
                    let availW = max(160, splitGeo.size.width - 14)
                    let leftW = min(max(availW * editorSplitRatio, 100), max(100, availW - 100))
                    let rightW = max(100, availW - leftW)
                    HStack(spacing: 0) {
                        editorWithAutocompleteOverlay(activeTab: activeTab, palette: palette)
                            .frame(width: leftW)
                        resizableSplitBar(
                            isHorizontal: false,
                            palette: palette,
                            onDragChanged: { value in
                                if dragStartEditorSplitRatio == nil {
                                    dragStartEditorSplitRatio = editorSplitRatio
                                }
                                let baseRatio = dragStartEditorSplitRatio ?? editorSplitRatio
                                let delta = value.translation.width / max(availW, 1)
                                editorSplitRatio = min(max(baseRatio + delta, 0.22), 0.78)
                            },
                            onDragEnded: {
                                dragStartEditorSplitRatio = nil
                            },
                            onDoubleTapReset: {
                                editorSplitRatio = 0.50
                            }
                        )
                        MarkdownMermaidPreviewView(markdown: activeTab.content, palette: palette, baseDirectoryURL: markdownBaseDir)
                            .frame(width: rightW)
                    }
                } else {
                    let availH = max(160, splitGeo.size.height - 14)
                    let topH = min(max(availH * editorSplitRatio, 90), max(90, availH - 90))
                    let bottomH = max(90, availH - topH)
                    VStack(spacing: 0) {
                        editorWithAutocompleteOverlay(activeTab: activeTab, palette: palette)
                            .frame(height: topH)
                        resizableSplitBar(
                            isHorizontal: true,
                            palette: palette,
                            onDragChanged: { value in
                                if dragStartEditorSplitRatio == nil {
                                    dragStartEditorSplitRatio = editorSplitRatio
                                }
                                let baseRatio = dragStartEditorSplitRatio ?? editorSplitRatio
                                let delta = value.translation.height / max(availH, 1)
                                editorSplitRatio = min(max(baseRatio + delta, 0.22), 0.78)
                            },
                            onDragEnded: {
                                dragStartEditorSplitRatio = nil
                            },
                            onDoubleTapReset: {
                                editorSplitRatio = 0.50
                            }
                        )
                        MarkdownMermaidPreviewView(markdown: activeTab.content, palette: palette, baseDirectoryURL: markdownBaseDir)
                            .frame(height: bottomH)
                    }
                }
            }
        } else {
            editorWithAutocompleteOverlay(activeTab: activeTab, palette: palette)
        }
    }

    /// The software keyboard is up for the code editor on a phone: everything except the tabs and the code steps
    /// aside, so the file being edited is not covered by panels and toolbars.
    private var editorTakesOver: Bool {
        isEditorKeyboardActive && !terminalFocus.active && terminalFocus.keyboardHeight > 1 && !isFullScreenZenMode
            && (horizontalSizeClass != .regular || UIDevice.current.userInterfaceIdiom == .phone)
    }

    /// The software keyboard is up for a terminal shown in the bottom panel.
    private var terminalTakesOver: Bool {
        terminalFocus.active && showBottomPanel && !isFullScreenZenMode && bottomTab == .terminal
    }

    @ViewBuilder
    private func bottomSplitSection(totalHeight: CGFloat, palette: IDEColorPalette) -> some View {
        let minBottomH: CGFloat = min(120, max(72, totalHeight * 0.25))
        let maxBottomH = max(minBottomH, min(totalHeight * 0.80, totalHeight - 110))
        let activeBottomH = min(
            max(customBottomPanelHeight ?? bottomDetent.height(in: totalHeight), minBottomH),
            maxBottomH
        )
        // Nothing to resize while the terminal has the whole height.
        if !terminalTakesOver {
        resizableSplitBar(
            isHorizontal: true,
            palette: palette,
            onDragChanged: { value in
                if dragStartBottomHeight == nil {
                    dragStartBottomHeight = activeBottomH
                }
                let base = dragStartBottomHeight ?? activeBottomH
                // Whole points only, and only when it moved: each change re-lays out the editor and the panel.
                let next = min(max(base - value.translation.height, 100), maxBottomH).rounded()
                if next != customBottomPanelHeight { customBottomPanelHeight = next }
            },
            onDragEnded: {
                dragStartBottomHeight = nil
                // Saved once, when the drag ends (it was written on every frame).
                if let height = customBottomPanelHeight {
                    UserDefaults.standard.set(Double(height), forKey: "3012.ui.bottomPanelHeight")
                }
            },
            onDoubleTapReset: {
                customBottomPanelHeight = nil
                UserDefaults.standard.removeObject(forKey: "3012.ui.bottomPanelHeight")
            }
        )
        }
        BottomConsolePreviewPanel(
            selectedTab: $bottomTab,
            detent: $bottomDetent,
            runner: runner,
            liveServer: liveServer,
            sshService: sshService,
            daemonService: daemonService,
            workspace: workspace,
            preferences: preferences,
            intelligence: intelligence,
            aiService: aiService,
            gitService: gitService,
            xtoolService: xtoolService,
            theosService: theosService,
            onJumpToLine: { line in
                triggerJumpToLine(line)
            },
            onFixDiagnosticWithAgent: { diag in
                fixDiagnosticWithAgent(diag)
            },
            onOpenDaemonManager: {
                showDaemonManagerSheet = true
            },
            onOpenShareSheet: {
                showLiveShareSheet = true
            },
            onFixRawErrorWithAgent: { rawError in
                fixRawErrorWithAgent(rawError)
            },
            onOpenSSHQuickSheet: {
                showSSHQuickSheet = true
            },
            onClose: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showBottomPanel = false
                }
            }
        )
        // While typing in the terminal it takes the whole height (the editor above is collapsed).
        .frame(height: terminalTakesOver ? nil : activeBottomH)
        .frame(maxHeight: terminalTakesOver ? .infinity : nil)
        .onChange(of: bottomDetent) { _ in
            customBottomPanelHeight = nil
        }
    }

    @ViewBuilder
    private func rightAISplitSection(totalWidth: CGFloat, maxWidth: CGFloat, palette: IDEColorPalette) -> some View {
        // `maxWidth` keeps the editor at its minimum width beside the docked explorer (IDELayoutPlan).
        let maxAIW = max(240, min(max(280, totalWidth * 0.65), maxWidth))
        let activeAIW = min(max(totalWidth * rightAIPanelRatio, 240), maxAIW)
        resizableSplitBar(
            isHorizontal: false,
            palette: palette,
            onDragChanged: { value in
                if dragStartRightAIWidth == nil {
                    dragStartRightAIWidth = activeAIW
                }
                let baseW = dragStartRightAIWidth ?? activeAIW
                let clampedW = min(max(baseW - value.translation.width, 240), maxAIW).rounded()
                let ratio = clampedW / max(totalWidth, 1)
                if abs(ratio * totalWidth - rightAIPanelRatio * totalWidth) >= 1 { rightAIPanelRatio = ratio }
            },
            onDragEnded: {
                dragStartRightAIWidth = nil
                UserDefaults.standard.set(Double(rightAIPanelRatio), forKey: "3012.ui.rightAIPanelRatio")
            },
            onDoubleTapReset: {
                rightAIPanelRatio = 0.38
            }
        )
        rightSecondarySidebar(palette: palette)
        .frame(width: activeAIW)
    }

    /// The right panel: Agent plus the extensions' view containers as tabs on top (Cursor desktop's secondary side
    /// bar). An extension's webview view is shown here, not as an editor tab or a bottom-bar button.
    @ViewBuilder
    private func rightSecondarySidebar(palette: IDEColorPalette) -> some View {
        let selected = rightSidebarSelection.flatMap { id in activityContainers.first { $0.id == id } }
        VStack(spacing: 0) {
            if !activityContainers.isEmpty {
                RightSidebarTabStrip(
                    items: activityContainers,
                    selection: $rightSidebarSelection,
                    palette: palette,
                    onSelect: { item in selectRightSidebar(item) },
                    onClose: { withAnimation(.easeInOut(duration: 0.2)) { showRightAIPanel = false } }
                )
            }
            if let item = selected {
                if let panel = extensionManager.webviewPanels.last(where: { $0.extensionID == item.extensionID }) {
                    ExtensionWebviewTabView(panel: panel, palette: palette)
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(preferences.tr("Đang mở \(item.title)…", "Opening \(item.title)…"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                        if !extensionManager.message.isEmpty {
                            Text(extensionManager.message)
                                .font(.system(size: 11))
                                .foregroundColor(Color(hex: palette.gutterForeground))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 16)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(hex: palette.editorBackground))
                }
            } else {
                AIAgentSidePanel(
                    aiService: aiService,
                    workspace: workspace,
                    runner: runner,
                    preferences: preferences,
                    intelligence: intelligence,
                    gitService: gitService,
                    sshService: sshService,
                    onOpenClaudeAccount: { showClaudeCodeSheet = true },
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showRightAIPanel = false
                        }
                    }
                )
            }
        }
        .onChange(of: extensionManager.activeWebviewPanelID) { _ in keepSidebarViewOutOfEditor() }
        .onChange(of: activityContainers) { items in
            if let id = rightSidebarSelection, !items.contains(where: { $0.id == id }) { rightSidebarSelection = nil }
        }
    }

    private func selectRightSidebar(_ item: ExtensionActivityContainer) {
        guard let ext = extensionManager.installed.first(where: { $0.id == item.extensionID }) else { return }
        if let view = item.webviewViews.first {
            rightSidebarSelection = item.id
            keepSidebarViewOutOfEditor()
            if !extensionManager.webviewPanels.contains(where: { $0.extensionID == item.extensionID }) {
                let file = workspace.activeTab?.fileURL
                let root = workspace.rootURL
                Task { await extensionManager.openView(view, of: ext, activeFile: file, workspaceRoot: root) }
            }
        } else if let view = item.treeViews.first {
            activityTreeTarget = ActivityTreeTarget(ext: ext, view: view)
        }
    }

    /// A webview the right panel shows must not also take over the editor area.
    private func keepSidebarViewOutOfEditor() {
        guard let id = rightSidebarSelection, let item = activityContainers.first(where: { $0.id == id }),
              let active = extensionManager.activeWebviewPanel, active.extensionID == item.extensionID else { return }
        extensionManager.activeWebviewPanelID = nil
    }

    @ViewBuilder
    private func resizableSplitBar(
        isHorizontal: Bool,
        palette: IDEColorPalette,
        onDragChanged: @escaping (DragGesture.Value) -> Void,
        onDragEnded: @escaping () -> Void,
        onDoubleTapReset: @escaping () -> Void
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(Color(hex: palette.headerBackground).opacity(0.90))
            Capsule()
                .fill(Color(hex: palette.accent).opacity(0.85))
                .frame(
                    width: isHorizontal ? 52 : 5,
                    height: isHorizontal ? 5 : 52
                )
        }
        .frame(height: isHorizontal ? 22 : nil)
        .frame(width: isHorizontal ? nil : 22)
        .frame(maxWidth: isHorizontal ? .infinity : nil, maxHeight: isHorizontal ? nil : .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    onDragChanged(value)
                }
                .onEnded { _ in
                    onDragEnded()
                }
        )
        .onTapGesture(count: 2) {
            withAnimation(.easeInOut(duration: 0.18)) {
                onDoubleTapReset()
            }
        }
        .overlay(Divider().overlay(Color.white.opacity(0.12)))
    }

    @ViewBuilder
    private func editorWithAutocompleteOverlay(activeTab: OpenTab, palette: IDEColorPalette) -> some View {
        ZStack(alignment: .bottomLeading) {
            RunestoneEditorView(
                fileURL: activeTab.fileURL,
                text: activeTab.content,
                language: activeTab.language,
                preferences: preferences,
                highlightedRanges: mergedHighlightedRanges(for: activeTab),
                ghostSuggestion: preferences.enableCodeCompletion ? intelligence.completions.first : nil,
                completionRequest: completionRequest,
                jumpRequest: jumpRequest,
                selectRangeRequest: selectRangeRequest,
                quickActionRequest: quickActionRequest,
                toggleCommentToken: toggleCommentToken,
                onAcceptPrimaryCompletion: {
                    guard preferences.enableCodeCompletion, let top = intelligence.completions.first else {
                        return false
                    }
                    applyCompletionCandidate(top)
                    return true
                },
                onTextChange: { updatedCode, range in
                    workspace.updateActiveContent(updatedCode, selectedRange: range, autoSave: preferences.enableAutoSave)
                    let allSnips = extStore.snippets
                    intelligence.updateCompletions(
                        in: updatedCode,
                        selectedRange: range,
                        language: activeTab.language,
                        snippets: allSnips,
                        enabled: preferences.enableCodeCompletion
                    )
                    intelligence.scheduleAnalysis(
                        code: updatedCode,
                        language: activeTab.language,
                        fileName: activeTab.title,
                        cursorLocation: range.location,
                        diagnosticsEnabled: preferences.enableLiveDiagnostics,
                        sshService: sshService
                    )
                    if showInlineFindBar {
                        recomputeFindMatches(in: updatedCode, jumpToFirst: false)
                    }
                },
                onSelectionChange: { range in
                    workspace.updateSelectionOnly(range)
                    let liveText = workspace.activeTab?.content ?? activeTab.content
                    intelligence.updateActiveBreadcrumb(cursorLocation: range.location, in: liveText)
                    if range.length > 0 {
                        intelligence.clearCompletions()
                    } else if let top = intelligence.completions.first,
                              range.location < top.replaceRange.location || range.location > top.replaceRange.upperBound {
                        intelligence.clearCompletions()
                    }
                },
                onToggleAI: {
                    withAnimation(IDEMotion.panel) {
                        showRightAIPanel.toggle()
                    }
                },
                onTriggerGoToLine: {
                    let cursor = cursorLineAndColumn(in: activeTab.content, location: activeTab.selectedRangeLocation)
                    goToLineInput = "\(cursor.line)"
                    showGoToLineAlert = true
                },
                onTriggerFindBar: {
                    openInlineFindBar()
                },
                onEditingChanged: { active in
                    isEditorKeyboardActive = active
                    if !active {
                        intelligence.clearCompletions()
                    }
                }
            )

            // Floating VS Code Smart IntelliSense & Parameter Signature Widget (hidden when keyboard closes)
            if isEditorKeyboardActive && preferences.enableCodeCompletion && (!intelligence.completions.isEmpty || intelligence.activeSignatureHint != nil) {
                liveAutocompleteFloatingBar(palette: palette)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private func completionKindColor(_ kind: CompletionKind, palette: IDEColorPalette) -> Color {
        switch kind {
        case .emmet: return .orange
        case .snippet: return Color(hex: palette.accent)
        case .method, .function: return Color(hex: palette.function)
        case .type: return Color(hex: palette.typeName)
        case .property: return Color(hex: palette.property)
        case .variable: return Color(hex: palette.variable)
        case .keyword: return Color(hex: palette.keyword)
        case .module: return Color(hex: palette.string)
        }
    }

    @ViewBuilder
    private func liveAutocompleteFloatingBar(palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            // 1. Live Function Parameter Signature Callout (when typing inside fn(...))
            if let sig = intelligence.activeSignatureHint {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(Color(hex: palette.function))
                    Text(sig)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(hex: palette.foreground))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if intelligence.completions.isEmpty {
                        Button {
                            intelligence.clearCompletions()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(Color(hex: palette.gutterForeground))
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(hex: palette.editorBackground).opacity(0.9))
                .cornerRadius(6)
            }

            // 2. Fuzzy / CamelCase / Member Dot / Emmet Completion Strip
            if !intelligence.completions.isEmpty {
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(intelligence.completions.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    applyCompletionCandidate(item)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: item.kind.systemIcon)
                                            .symbolRenderingMode(.hierarchical)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundColor(completionKindColor(item.kind, palette: palette))

                                        Text(item.label)
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                            .foregroundColor(Color(hex: palette.foreground))

                                        Text(item.detail)
                                            .font(.system(size: 10))
                                            .foregroundColor(Color(hex: palette.gutterForeground))
                                            .lineLimit(1)

                                        if idx == 0 {
                                            Text("Tab")
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color(hex: palette.accent).opacity(0.22))
                                                .foregroundColor(Color(hex: palette.accent))
                                                .cornerRadius(3)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(Color(hex: palette.editorBackground))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(idx == 0 ? Color(hex: palette.accent).opacity(0.8) : Color.white.opacity(0.08), lineWidth: 1)
                                    )
                                    .cornerRadius(7)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    Button {
                        intelligence.clearCompletions()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                            .frame(width: 24, height: 24)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(hex: palette.headerBackground).opacity(0.97))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color(hex: palette.currentLineBackground), lineWidth: 1)
        )
        .cornerRadius(9)
        .shadow(color: .black.opacity(0.32), radius: 8, x: 0, y: 3)
    }

    // MARK: - Slim Sub-Toolbar (Breadcrumbs + Language Mode + Format + Quick Tools + Diagnostics + Timeline)
    @ViewBuilder
    private func editorSubToolbar(activeTab: OpenTab, palette: IDEColorPalette) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // 1. Breadcrumb & Symbol Outline Trigger
                if preferences.showBreadcrumbs {
                    Button {
                        showSymbolOutlineSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(workspace.relativePath(for: activeTab.fileURL))
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundColor(Color(hex: palette.gutterForeground))
                                .fixedSize(horizontal: true, vertical: false)

                            if let activeSym = intelligence.activeBreadcrumbSymbol {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundColor(Color(hex: palette.gutterForeground))
                                Text(activeSym)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundColor(Color(hex: palette.accent))
                                    .fixedSize(horizontal: true, vertical: false)
                            } else if !intelligence.symbols.isEmpty {
                                Image(systemName: "list.bullet.indent")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(Color(hex: palette.gutterForeground))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }

                // 1.5 Live Cursor Position (Ln, Col) + 1-Tap Go to Line
                let cursorPos = cursorLineAndColumn(in: activeTab.content, location: activeTab.selectedRangeLocation)
                Button {
                    goToLineInput = "\(cursorPos.line)"
                    showGoToLineAlert = true
                } label: {
                    Text("Ln \(cursorPos.line), Col \(cursorPos.column)")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: palette.currentLineBackground))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)

                // 2. Markdown & Mermaid Live Preview Mode Picker
                if activeTab.language == .markdown {
                    HStack(spacing: 2) {
                        ForEach(MarkdownDisplayMode.allCases) { mode in
                            Button {
                                markdownMode = mode
                            } label: {
                                Text(mode.rawValue)
                                    .font(.system(size: 9.5, weight: markdownMode == mode ? .bold : .regular))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(markdownMode == mode ? Color(hex: palette.accent) : Color.clear)
                                    .foregroundColor(markdownMode == mode ? .white : Color(hex: palette.gutterForeground))
                                    .cornerRadius(4)
                            }
                        }
                    }
                    .padding(1)
                    .background(Color(hex: palette.currentLineBackground))
                    .cornerRadius(5)
                }

                // 3. VS Code Language Mode Selector Badge (64 Languages + Auto-Detect)
                Button {
                    showLanguagePickerSheet = true
                } label: {
                    HStack(spacing: 3) {
                        FileLanguageIconView(language: activeTab.language, fileName: activeTab.title, size: 9.5)
                        Text(activeTab.language.shortBadgeName)
                            .font(.system(size: 9.5, weight: .semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: palette.currentLineBackground))
                    .foregroundColor(Color(hex: palette.foreground))
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)

                // 4. 1-Tap Format Code Button
                Button {
                    formatActiveFile()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(preferences.tr("Format", "Format"))
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: palette.currentLineBackground))
                    .foregroundColor(Color(hex: palette.foreground))
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)

                // 4.1 1-Tap Toggle Comment & Inline Find/Replace Pills
                Button {
                    toggleCommentToken += 1
                } label: {
                    Text("//")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: palette.currentLineBackground))
                        .foregroundColor(Color(hex: palette.foreground))
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)

                Button {
                    if showInlineFindBar {
                        showInlineFindBar = false
                        findMatchRanges = []
                    } else {
                        openInlineFindBar()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(preferences.tr("Tìm", "Find"))
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(showInlineFindBar ? Color(hex: palette.accent).opacity(0.22) : Color(hex: palette.currentLineBackground))
                    .foregroundColor(showInlineFindBar ? Color(hex: palette.accent) : Color(hex: palette.foreground))
                    .cornerRadius(4)
                }
                .buttonStyle(.plain)

                // 4.2 Quick Line / Clipboard Menu (Cut, Select All, Duplicate/Delete Line)
                if activeTab.selectedRangeLength > 0 {
                    Menu {
                        Button {
                            runSelectionAIAction(
                                slashCommand: "/explain",
                                instruction: "Giải thích rõ đoạn code đang chọn ở trên hoạt động như thế nào."
                            )
                        } label: {
                            Label(preferences.tr("Giải thích đoạn chọn (/explain)", "Explain Selection (/explain)"), systemImage: "text.bubble")
                        }
                        Button {
                            runSelectionAIAction(
                                slashCommand: "/refactor",
                                instruction: "Tối ưu / Refactor đoạn code đang chọn cho sạch hơn, nhanh hơn và đề xuất bằng <file_edit>."
                            )
                        } label: {
                            Label(preferences.tr("Tối ưu đoạn chọn (/refactor)", "Refactor Selection (/refactor)"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        Button {
                            runSelectionAIAction(
                                slashCommand: "/fix",
                                instruction: "Tìm lỗi tiềm ẩn trong đoạn code đang chọn và sửa lại bằng <file_edit>."
                            )
                        } label: {
                            Label(preferences.tr("Tìm & sửa lỗi đoạn chọn (/fix)", "Fix Selection (/fix)"), systemImage: "wrench.and.screwdriver")
                        }
                        Button {
                            runSelectionAIAction(
                                slashCommand: "/test",
                                instruction: "Viết Unit Test cho đoạn code đang chọn và đề xuất bằng <file_edit>."
                            )
                        } label: {
                            Label(preferences.tr("Viết Test cho đoạn chọn (/test)", "Generate Tests (/test)"), systemImage: "checkmark.seal")
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "cpu")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("AI")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: palette.accent).opacity(0.22))
                        .foregroundColor(Color(hex: palette.accent))
                        .cornerRadius(4)
                    }
                }

                Menu {
                    Button { triggerQuickAction(.undo) } label: {
                        Label(preferences.tr("Hoàn tác (Ctrl+Z)", "Undo (Ctrl+Z)"), systemImage: "arrow.uturn.backward")
                    }
                    Button { triggerQuickAction(.redo) } label: {
                        Label(preferences.tr("Làm lại (Ctrl+Y)", "Redo (Ctrl+Y)"), systemImage: "arrow.uturn.forward")
                    }
                    Divider()
                    Button { triggerQuickAction(.copy) } label: {
                        Label(preferences.tr("Sao chép / Dòng hiện tại (Ctrl+C)", "Copy / Current Line (Ctrl+C)"), systemImage: "doc.on.doc")
                    }
                    Button { triggerQuickAction(.paste) } label: {
                        Label(preferences.tr("Dán (Ctrl+V)", "Paste (Ctrl+V)"), systemImage: "doc.on.clipboard")
                    }
                    Button { triggerQuickAction(.cut) } label: {
                        Label(preferences.tr("Cắt / Dòng hiện tại (Ctrl+X)", "Cut / Current Line (Ctrl+X)"), systemImage: "scissors")
                    }
                    Button { triggerQuickAction(.selectAll) } label: {
                        Label(preferences.tr("Chọn tất cả (Ctrl+A)", "Select All (Ctrl+A)"), systemImage: "selection.pin.in.out")
                    }
                    Divider()
                    Button { toggleCommentToken += 1 } label: {
                        Label(preferences.tr("Chú thích dòng (Cmd+/)", "Toggle Comment (Cmd+/)"), systemImage: "number")
                    }
                    Button { triggerQuickAction(.moveLineUp) } label: {
                        Label(preferences.tr("Đẩy dòng lên (Alt+↑)", "Move Line Up (Alt+↑)"), systemImage: "arrow.up.to.line")
                    }
                    Button { triggerQuickAction(.moveLineDown) } label: {
                        Label(preferences.tr("Đẩy dòng xuống (Alt+↓)", "Move Line Down (Alt+↓)"), systemImage: "arrow.down.to.line")
                    }
                    Button { triggerQuickAction(.duplicateLine) } label: {
                        Label(preferences.tr("Nhân đôi dòng", "Duplicate Line"), systemImage: "plus.square.on.square")
                    }
                    Button { triggerQuickAction(.deleteLine) } label: {
                        Label(preferences.tr("Xóa dòng hiện tại", "Delete Line"), systemImage: "delete.left")
                    }
                    Divider()
                    Button { openInlineFindBar() } label: {
                        Label(preferences.tr("Tìm & Thay thế (Cmd+F)", "Find & Replace (Cmd+F)"), systemImage: "magnifyingglass")
                    }
                    Button {
                        goToLineInput = "\(cursorPos.line)"
                        showGoToLineAlert = true
                    } label: {
                        Label(preferences.tr("Đi tới dòng... (Ctrl+G)", "Go to Line... (Ctrl+G)"), systemImage: "arrow.right.to.line")
                    }
                    Button { workspace.reopenLastClosedTab() } label: {
                        Label(preferences.tr("Mở lại Tab vừa đóng (Cmd+Shift+T)", "Reopen Closed Tab (Cmd+Shift+T)"), systemImage: "arrow.uturn.left.circle")
                    }
                    .disabled(!workspace.canReopenClosedTab)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "scissors")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(preferences.tr("Sửa", "Edit"))
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: palette.currentLineBackground))
                    .foregroundColor(Color(hex: palette.foreground))
                    .cornerRadius(4)
                }

                // 4.5 Theos Build Pill (when inside a Theos project or Logos/control file)
                if isTheosBuildContext(activeTab: activeTab) {
                    Button {
                        showTheosBuilderSheet = true
                    } label: {
                        HStack(spacing: 3) {
                            if theosService.isBuilding {
                                ProgressView().scaleEffect(0.55)
                            } else {
                                Image(systemName: "hammer.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            Text("Theos .deb")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: palette.accent).opacity(0.18))
                        .foregroundColor(Color(hex: palette.accent))
                        .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                }

                // 4.6 xtool SwiftPM / .ipa Pill
                if isXtoolBuildContext(activeTab: activeTab) {
                    Button {
                        showXtoolBuilderSheet = true
                    } label: {
                        HStack(spacing: 3) {
                            if xtoolService.isBuilding || xtoolService.isInjecting {
                                ProgressView().scaleEffect(0.55)
                            } else {
                                Image(systemName: "cube.transparent.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            Text("xtool .ipa")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.18))
                        .foregroundColor(.blue)
                        .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                }

                // 5. Quick Smart Autocomplete Status Pill (1-Tap Toggle)
                Button {
                    preferences.enableCodeCompletion.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "text.cursor")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(preferences.enableCodeCompletion
                             ? preferences.tr("Gợi ý: ON", "Hint: ON", zh: "提示: 开", ja: "補完: ON", ko: "자동완성: ON", ru: "Подсказки: ВКЛ", es: "Sugerir: ON")
                             : preferences.tr("Gợi ý: OFF", "Hint: OFF", zh: "提示: 关", ja: "補完: OFF", ko: "자동완성: OFF", ru: "Подсказки: ВЫКЛ", es: "Sugerir: OFF"))
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(preferences.enableCodeCompletion ? Color(hex: palette.accent).opacity(0.16) : Color(hex: palette.currentLineBackground))
                    .foregroundColor(preferences.enableCodeCompletion ? Color(hex: palette.accent) : Color(hex: palette.gutterForeground))
                    .cornerRadius(4)
                }

                // 6. Inline Error / Warning Status Pill (Tap opens Problems or jumps to error)
                Button {
                    if !preferences.enableLiveDiagnostics {
                        preferences.enableLiveDiagnostics = true
                    } else {
                        bottomTab = .problems
                        withAnimation { showBottomPanel = true }
                        if let firstDiag = intelligence.diagnostics.first {
                            triggerJumpToLine(firstDiag.line)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        if !preferences.enableLiveDiagnostics {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 9.5))
                            Text(preferences.tr("Báo lỗi: OFF", "Lint: OFF", zh: "诊断: 关", ja: "診断: OFF", ko: "진단: OFF", ru: "Ошибки: ВЫКЛ", es: "Errores: OFF"))
                                .font(.system(size: 9.5, weight: .semibold))
                        } else if intelligence.errorCount > 0 {
                            Image(systemName: "xmark.octagon")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("\(intelligence.errorCount) \(preferences.tr("lỗi", "err", zh: "错", ja: "エラー", ko: "오류", ru: "ош.", es: "err"))")
                                .font(.system(size: 9.5, weight: .bold))
                        } else if intelligence.warningCount > 0 {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("\(intelligence.warningCount) \(preferences.tr("cảnh báo", "warn", zh: "警", ja: "警告", ko: "경고", ru: "пред.", es: "aviso"))")
                                .font(.system(size: 9.5, weight: .bold))
                        } else {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("0 \(preferences.tr("lỗi", "err", zh: "错", ja: "エラー", ko: "오류", ru: "ош.", es: "err"))")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(diagnosticPillBackground(palette: palette))
                    .foregroundColor(diagnosticPillForeground(palette: palette))
                    .cornerRadius(4)
                }

                // 7. Local File Version Timeline Button
                Button {
                    showTimelineSheet = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }

                // 8. 1-Tap Full-Screen Zen Mode Toggle
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isFullScreenZenMode.toggle()
                    }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Color(hex: palette.accent))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color(hex: palette.accent).opacity(0.14))
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 27)
        .background(Color(hex: palette.sidebarBackground))
        .overlay(alignment: .bottom) {
            Divider().overlay(Color.white.opacity(0.06))
        }
    }

    // MARK: - VS Code Inline Find & Replace Bar (Undo-Safe)
    @ViewBuilder
    private func inlineFindReplaceBar(activeTab: OpenTab, palette: IDEColorPalette) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        showReplaceRow.toggle()
                    }
                } label: {
                    Image(systemName: showReplaceRow ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .frame(width: 22, height: 26)
                        .background(Color(hex: palette.currentLineBackground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)

                HStack(spacing: 4) {
                    TextField(preferences.tr("Tìm trong file...", "Find in file..."), text: $findQuery)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Color(hex: palette.foreground))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { stepFindMatch(forward: true) }
                        .onChange(of: findQuery) { _ in
                            recomputeFindMatches(jumpToFirst: true)
                        }

                    if !findQuery.isEmpty {
                        Button {
                            findQuery = ""
                            findMatchRanges = []
                            currentFindMatchIndex = 0
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Color(hex: palette.gutterForeground))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color(hex: palette.editorBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.white.opacity(0.1), lineWidth: 0.8)
                )
                .cornerRadius(5)

                Text(findMatchRanges.isEmpty ? (findQuery.isEmpty ? "0/0" : "0/0") : "\(currentFindMatchIndex + 1)/\(findMatchRanges.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(findMatchRanges.isEmpty && !findQuery.isEmpty ? .red : Color(hex: palette.gutterForeground))
                    .fixedSize(horizontal: true, vertical: false)

                Button {
                    findCaseSensitive.toggle()
                    recomputeFindMatches(jumpToFirst: true)
                } label: {
                    Text("Aa")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .frame(width: 25, height: 26)
                        .background(findCaseSensitive ? Color(hex: palette.accent).opacity(0.28) : Color(hex: palette.currentLineBackground))
                        .foregroundColor(findCaseSensitive ? Color(hex: palette.accent) : Color(hex: palette.foreground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)

                Button { stepFindMatch(forward: false) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 26)
                        .background(Color(hex: palette.currentLineBackground))
                        .foregroundColor(Color(hex: palette.foreground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .disabled(findMatchRanges.isEmpty)

                Button { stepFindMatch(forward: true) } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 26)
                        .background(Color(hex: palette.currentLineBackground))
                        .foregroundColor(Color(hex: palette.foreground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .disabled(findMatchRanges.isEmpty)

                Button {
                    showInlineFindBar = false
                    findMatchRanges = []
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .frame(width: 24, height: 26)
                        .background(Color(hex: palette.currentLineBackground))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
            }

            if showReplaceRow {
                HStack(spacing: 5) {
                    Spacer().frame(width: 22)

                    TextField(preferences.tr("Thay bằng...", "Replace with..."), text: $replaceQuery)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Color(hex: palette.foreground))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color(hex: palette.editorBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.white.opacity(0.1), lineWidth: 0.8)
                        )
                        .cornerRadius(5)

                    Button {
                        replaceCurrentFindMatch()
                    } label: {
                        Text(preferences.tr("Thay", "Replace"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(Color(hex: palette.currentLineBackground))
                            .foregroundColor(Color(hex: palette.foreground))
                            .cornerRadius(5)
                    }
                    .buttonStyle(.plain)
                    .disabled(findMatchRanges.isEmpty)

                    Button {
                        replaceAllFindMatches()
                    } label: {
                        Text(preferences.tr("Tất cả", "All"))
                            .font(.system(size: 10.5, weight: .bold))
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(Color(hex: palette.accent).opacity(0.22))
                            .foregroundColor(Color(hex: palette.accent))
                            .cornerRadius(5)
                    }
                    .buttonStyle(.plain)
                    .disabled(findMatchRanges.isEmpty)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color(hex: palette.sidebarBackground))
        .overlay(alignment: .bottom) {
            Divider().overlay(Color.white.opacity(0.08))
        }
    }

    private func diagnosticPillBackground(palette: IDEColorPalette) -> Color {
        if !preferences.enableLiveDiagnostics { return Color(hex: palette.currentLineBackground) }
        if intelligence.errorCount > 0 { return Color.red.opacity(0.18) }
        if intelligence.warningCount > 0 { return Color.orange.opacity(0.18) }
        return Color.green.opacity(0.14)
    }

    private func diagnosticPillForeground(palette: IDEColorPalette) -> Color {
        if !preferences.enableLiveDiagnostics { return Color(hex: palette.gutterForeground) }
        if intelligence.errorCount > 0 { return .red }
        if intelligence.warningCount > 0 { return .orange }
        return .green
    }

    // MARK: - Top Header Bar (Workspace + Quick Undo/Redo/Copy/Paste + Run + Agent)
    // MARK: - Activity bar (VS Code)

    private func activityBar(vertical: Bool, palette: IDEColorPalette, compact: Bool = false, showHideKeyboard: Bool = false) -> some View {
        IDEActivityBar(
            vertical: vertical,
            compact: compact,
            showHideKeyboard: showHideKeyboard,
            palette: palette,
            preferences: preferences,
            isActive: { item in
                switch item {
                case .explorer: return showLeftExplorer && explorerActivity == .explorer
                case .search: return showLeftExplorer && explorerActivity == .search
                case .git: return showLeftExplorer && explorerActivity == .git
                case .terminal: return showBottomPanel && bottomTab == .terminal
                case .agent: return showRightAIPanel
                case .extensions, .settings: return false
                }
            },
            badge: { item in
                switch item {
                case .git: return !gitService.changedFiles.isEmpty
                case .terminal: return !showBottomPanel && sshService.isConnected
                default: return false
                }
            },
            onSelect: { item in handleActivity(item) },
            extensionItems: vertical ? activityContainers : [],
            onSelectExtension: { item in openActivityContainer(item) }
        )
    }

    /// An extension's activity-bar button: its webview view opens as an editor tab, a tree view as a sheet.
    private func openActivityContainer(_ item: ExtensionActivityContainer) {
        guard let ext = extensionManager.installed.first(where: { $0.id == item.extensionID }) else { return }
        showLeftExplorer = false
        if !item.webviewViews.isEmpty {
            // Webview views live in the right panel (Cursor-style secondary side bar).
            withAnimation(IDEMotion.panel) { showRightAIPanel = true }
            selectRightSidebar(item)
        } else if let view = item.treeViews.first {
            activityTreeTarget = ActivityTreeTarget(ext: ext, view: view)
        }
    }

    private func handleActivity(_ item: IDEActivityItem) {
        withAnimation(IDEMotion.panel) {
            applyActivity(item)
        }
    }

    private func applyActivity(_ item: IDEActivityItem) {
        switch item {
        case .explorer, .search, .git:
            let tab: SidebarActivityTab = item == .explorer ? .explorer : (item == .search ? .search : .git)
            if showLeftExplorer && explorerActivity == tab {
                showLeftExplorer = false
            } else {
                explorerActivity = tab
                showLeftExplorer = true
            }
        case .terminal:
            if showBottomPanel && bottomTab == .terminal {
                showBottomPanel = false
            } else {
                bottomTab = .terminal
                showBottomPanel = true
            }
        case .agent:
            showRightAIPanel.toggle()
        case .extensions:
            // A docked explorer stays beside the editor (VS Code); a drawer gets out of the sheet's way.
            if !layoutPlan(windowSize).explorerDocks { showLeftExplorer = false }
            showExtensionsSheet = true
        case .settings:
            if !layoutPlan(windowSize).explorerDocks { showLeftExplorer = false }
            showSettingsSheet = true
        }
    }

    @ViewBuilder
    private func topHeaderBar(palette: IDEColorPalette, containerWidth: CGFloat) -> some View {
        let isUltraNarrow = containerWidth < 355
        let isCompactPhone = containerWidth < 395

        HStack(spacing: isUltraNarrow ? 4 : 6) {
            // The mark opens the sidebar, as VS Code's top-left corner holds its menu.
            Button {
                IDEHaptics.selection()
                withAnimation(IDEMotion.panel) {
                    if !showLeftExplorer { explorerActivity = .explorer }
                    showLeftExplorer.toggle()
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    IDECodeMarkVector(size: 28)
                        .frame(width: 34, height: 34)
                    if sshService.isConnected {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(IDEPressStyle())
            .accessibilityLabel(preferences.tr("Mở thanh bên", "Open sidebar"))

            IDECommandCenter(
                title: workspace.workspaceDisplayName == "~" ? preferences.tr("Tìm kiếm", "Search") : workspace.workspaceDisplayName,
                compact: containerWidth < 600,
                dot: pcSyncService.isConnected ? (pcSyncService.transportMode == .wifiLAN ? Color.green : Color.cyan) : nil,
                palette: palette,
                label: preferences.tr("Tìm lệnh và tệp", "Search commands and files")
            ) {
                showCommandPalette = true
            }

            // Undo / redo while a file is open (copy and paste too where there is room).
            if workspace.activeTab != nil {
                HStack(spacing: 0) {
                    quickHeaderEditButton(icon: "arrow.uturn.backward", palette: palette) {
                        triggerQuickAction(.undo)
                    }
                    quickHeaderEditButton(icon: "arrow.uturn.forward", palette: palette) {
                        triggerQuickAction(.redo)
                    }
                    if containerWidth >= 430 {
                        quickHeaderEditButton(icon: "doc.on.doc", palette: palette) {
                            triggerQuickAction(.copy)
                        }
                        quickHeaderEditButton(icon: "doc.on.clipboard", palette: palette) {
                            triggerQuickAction(.paste)
                        }
                    }
                }
            }

            // 1-Tap Smart Run Button (long press: other ways to run this file or project)
            Menu {
                ForEach(runPlans) { plan in
                    Button {
                        workspace.saveAllTabs()
                        runInTerminal(plan)
                    } label: {
                        Label(plan.title, systemImage: plan.port == nil ? "terminal" : "globe")
                    }
                }
                if !runPlans.isEmpty { Divider() }
                Button {
                    runInOutputPanel()
                } label: {
                    Label(preferences.tr("Chạy ở ô Kết quả", "Run into the Output panel"), systemImage: "text.alignleft")
                }
            } label: {
                ObservedRunLabel(runner: runner, compact: isCompactPhone, tint: Color(hex: palette.accent))
            } primaryAction: {
                triggerSmartRun()
            }
            .onAppear { refreshRunPlans() }
            .onChange(of: workspace.activeTabID) { _ in refreshRunPlans() }
            .onChange(of: workspace.rootURL) { _ in refreshRunPlans() }

            // Tools & Intelligence Menu (Equatable wrapper prevents scroll reset on high-frequency updates)
            HeaderToolsMenuView(
                appLanguage: preferences.appLanguage,
                activeLanguageBadge: workspace.activeTab?.language.shortBadgeName ?? "Auto",
                enableCodeCompletion: preferences.enableCodeCompletion,
                enableLiveDiagnostics: preferences.enableLiveDiagnostics,
                formatOnSave: preferences.formatOnSave,
                liveServerRunning: liveServer.isRunning,
                liveServerPort: liveServer.port,
                isShareLinkEnabled: liveServer.isShareLinkEnabled,
                sharedViewerCount: liveServer.sharedViewerCount,
                sshConnected: sshService.isConnected,
                pcSyncConnected: pcSyncService.isConnected,
                pcSyncTransportLabel: pcSyncService.transportMode.badgeLabel,
                githubLogin: githubAuth.activeAccount?.login ?? "",
                isFullScreenZen: isFullScreenZenMode,
                foregroundHex: palette.foreground,
                accentHex: palette.accent,
                onCommandPalette: { showCommandPalette = true },
                onSaveSnapshot: { saveActiveTabWithCheckpoint() },
                onSymbolOutline: {
                    if workspace.activeTab != nil {
                        showSymbolOutlineSheet = true
                    }
                },
                onTimeline: {
                    if workspace.activeTab != nil {
                        showTimelineSheet = true
                    }
                },
                onSetCodeCompletion: { preferences.enableCodeCompletion = $0 },
                onSetLiveDiagnostics: { preferences.enableLiveDiagnostics = $0 },
                onSetFormatOnSave: { preferences.formatOnSave = $0 },
                onLanguagePicker: {
                    if workspace.activeTab != nil {
                        showLanguagePickerSheet = true
                    }
                },
                onFormatDocument: { formatActiveFile() },
                onToggleFullScreenZen: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isFullScreenZenMode.toggle()
                    }
                },
                onOpenSafari: {
                    if !liveServer.isRunning {
                        liveServer.start(serving: workspace.rootURL, keepAliveInBackground: preferences.keepServerInBackground)
                    } else if preferences.keepServerInBackground {
                        liveServer.updateBackgroundKeepAlive(enabled: true)
                    }
                    let rel: String
                    if let active = workspace.activeTab, active.language == .html {
                        rel = workspace.relativePath(for: active.fileURL)
                    } else {
                        rel = "index.html"
                    }
                    liveServer.openInSafari(relativePath: rel)
                },
                onOpenLiveShare: {
                    if !liveServer.isRunning {
                        liveServer.start(serving: workspace.rootURL, keepAliveInBackground: preferences.keepServerInBackground)
                    } else if preferences.keepServerInBackground {
                        liveServer.updateBackgroundKeepAlive(enabled: true)
                    }
                    liveServer.refreshLANAddress()
                    showLiveShareSheet = true
                },
                onOpenSplitPreview: {
                    bottomTab = .livePreview
                    withAnimation { showBottomPanel = true }
                },
                onToggleTerminal: {
                    bottomTab = .terminal
                    withAnimation { showBottomPanel.toggle() }
                },
                onOpenFindBar: { openInlineFindBar() },
                onOpenPCSync: { showPCSyncSheet = true },
                onOpenGitHub: {
                    githubSheetInitialTab = githubAuth.isSignedIn ? 1 : 0
                    showGitHubSheet = true
                },
                onOpenPowerTools: { showPowerToolsSheet = true },
                onScaffoldStarter: { kind in
                    _ = workspace.scaffoldStarterTemplate(kind: kind)
                    liveServer.updateRootDirectory(workspace.rootURL)
                },
                onOpenDaemonManager: { showDaemonManagerSheet = true },
                onOpenTheos: { showTheosBuilderSheet = true },
                onOpenXtool: { showXtoolBuilderSheet = true },
                onPickFile: { presentWorkspaceDocumentPicker(.singleFile) },
                onPickFolder: { showOpenFolderHubSheet = true },
                onPickZip: { presentWorkspaceDocumentPicker(.zip) },
                onExportZip: { exportWorkspaceAsZipAndShare() },
                onOpenThemeStudio: { showThemeStudioDirect = true },
                onSelectLanguage: { preferences.appLanguage = $0 },
                onOpenSettings: { showSettingsSheet = true },
                tr: { vi, en, zh, ja, ko, ru, es in
                    preferences.tr(vi, en, zh: zh, ja: ja, ko: ko, ru: ru, es: es)
                },
                langDisplayName: { lang in
                    lang.displayName(in: preferences.appLanguage)
                }
            )
            .equatable()

            // Coding Agent Button
            Button {
                IDEHaptics.selection()
                withAnimation(IDEMotion.panel) {
                    showRightAIPanel.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                    if !isCompactPhone {
                        Text("Agent")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .padding(.horizontal, isCompactPhone ? 0 : 10)
                .frame(width: isCompactPhone ? 32 : nil, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(showRightAIPanel ? Color(hex: palette.accent) : Color(hex: palette.currentLineBackground)))
                .foregroundColor(showRightAIPanel ? .white : Color(hex: palette.foreground))
                .contentShape(Rectangle())
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(IDEPressStyle())
            .accessibilityLabel("Agent")
        }
        .padding(.horizontal, isUltraNarrow ? 6 : 8)
        .frame(height: 44)
        .background(Color(hex: palette.headerBackground).ignoresSafeArea(.container, edges: .top))
        .overlay(Rectangle().fill(Color(hex: palette.foreground).opacity(0.08)).frame(height: 1), alignment: .bottom)
    }

    private func statusBar(palette: IDEColorPalette) -> some View {
        IDEStatusBar(
            palette: palette,
            noMachine: preferences.tr("Chưa có Linux", "No Linux yet"),
            branch: gitService.currentBranch,
            changes: gitService.changedFiles.count,
            language: workspace.activeTab?.language.shortBadgeName ?? "",
            version: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "7.0.0",
            onMachine: { handleActivity(.terminal) },
            onBranch: { handleActivity(.git) },
            onLanguage: { showLanguagePickerSheet = true }
        )
    }

    @ViewBuilder
    private func quickHeaderEditButton(icon: String, palette: IDEColorPalette, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color(hex: palette.foreground))
                .frame(width: 28, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(IDEPressStyle())
    }

    // MARK: - Dedicated VS Code Open File Tab Strip (Newest Left -> Older pushed Right)
    @ViewBuilder
    private func openFilesTabStrip(palette: IDEColorPalette) -> some View {
        HStack(spacing: 0) {
            if !editorTakesOver {
                Menu {
                    Button {
                        quickNewFileName = ""
                        showQuickNewFileAlert = true
                    } label: {
                        Label(preferences.tr("Tệp mới", "New file"), systemImage: "doc.badge.plus")
                    }
                    Button {
                        presentWorkspaceDocumentPicker(.singleFile)
                    } label: {
                        Label(preferences.tr("Mở tệp…", "Open file…"), systemImage: "arrow.up.doc")
                    }
                    if workspace.canReopenClosedTab {
                        Button {
                            workspace.reopenLastClosedTab()
                        } label: {
                            Label(preferences.tr("Mở lại tab vừa đóng", "Reopen closed tab"), systemImage: "arrow.uturn.left.circle")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(hex: palette.foreground))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(preferences.tr("Tệp mới hoặc mở tệp", "New or open file"))
            }

            ScrollViewReader { scrollProxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(workspace.openTabs) { tab in
                            let isSelected = (workspace.activeTabID == tab.id && extensionManager.activeWebviewPanelID == nil)
                            let isRemoteSFTP = (sshService.remotePathBound(to: tab.fileURL) != nil)
                            let tabDiffStatus = workspace.diffStatus(for: tab.fileURL)
                            let tabStatusColor: Color = {
                                if let hex = tabDiffStatus.colorHex(isDark: palette.isDark) {
                                    return Color(hex: hex)
                                }
                                return Color(hex: isSelected ? palette.foreground : palette.gutterForeground)
                            }()

                            VStack(spacing: 0) {
                                HStack(spacing: 5) {
                                    if tab.isPinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundColor(Color(hex: palette.accent))
                                    }
                                    if isRemoteSFTP {
                                        Image(systemName: "icloud")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundColor(.cyan)
                                    } else {
                                        FileLanguageIconView(language: tab.language, fileName: tab.title, size: 11)
                                    }

                                    Text(tab.title)
                                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                                        .foregroundColor(tabStatusColor)
                                        .strikethrough(tabDiffStatus.isStrikethrough, color: tabStatusColor)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)

                                    if let badge = tabDiffStatus.badgeText {
                                        Text(badge)
                                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                            .foregroundColor(tabStatusColor)
                                    } else if tab.isDirty {
                                        Circle()
                                            .fill(Color(hex: palette.accent))
                                            .frame(width: 5.5, height: 5.5)
                                    }

                                    Button {
                                        workspace.closeTab(tab.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundColor(Color(hex: palette.gutterForeground))
                                            .frame(width: 24, height: 30)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(IDEPressStyle())
                                }
                                .padding(.leading, 12)
                                .padding(.trailing, 4)
                                .frame(height: 36)
                            }
                            .background(isSelected ? Color(hex: palette.editorBackground) : Color.clear)
                            .overlay(Rectangle().fill(isSelected ? Color(hex: palette.accent) : Color.clear).frame(height: 2),
                                     alignment: .top)
                            .overlay(Rectangle().fill(Color(hex: palette.foreground).opacity(0.08)).frame(width: 1),
                                     alignment: .trailing)
                            .contentShape(Rectangle())
                            .id(tab.id)
                            .onTapGesture {
                                extensionManager.activeWebviewPanelID = nil
                                workspace.activeTabID = tab.id
                            }
                            .contextMenu {
                                Button {
                                    workspace.togglePinTab(tab.id)
                                } label: {
                                    Label(
                                        tab.isPinned
                                            ? preferences.tr("Bỏ ghim Tab", "Unpin Tab")
                                            : preferences.tr("Ghim Tab bên trái", "Pin Tab"),
                                        systemImage: tab.isPinned ? "pin.slash" : "pin"
                                    )
                                }
                                Button {
                                    workspace.moveTabToFront(tab.id)
                                } label: {
                                    Label(preferences.tr("Đưa sang trái (Đầu danh sách)", "Move Tab to Leftmost"), systemImage: "arrow.left.to.line")
                                }
                                Button {
                                    UIPasteboard.general.string = workspace.relativePath(for: tab.fileURL)
                                } label: {
                                    Label(preferences.tr("Sao chép đường dẫn", "Copy Relative Path"), systemImage: "doc.on.doc")
                                }
                                if workspace.canReopenClosedTab {
                                    Button {
                                        workspace.reopenLastClosedTab()
                                    } label: {
                                        Label(preferences.tr("Mở lại Tab vừa đóng", "Reopen Closed Tab"), systemImage: "arrow.uturn.left.circle")
                                    }
                                }
                                Divider()
                                Button {
                                    workspace.closeTab(tab.id)
                                } label: {
                                    Label(preferences.tr("Đóng Tab này", "Close Tab"), systemImage: "xmark")
                                }
                                Button {
                                    workspace.closeOtherTabs(keeping: tab.id)
                                } label: {
                                    Label(preferences.tr("Đóng các Tab khác", "Close Other Tabs"), systemImage: "xmark.square")
                                }
                                Button(role: .destructive) {
                                    workspace.closeAllTabs()
                                } label: {
                                    Label(preferences.tr("Đóng tất cả Tab", "Close All Tabs"), systemImage: "trash")
                                }
                            }
                        }

                        // Tabs opened by VS Code extensions (webview panels)
                        ForEach(extensionManager.webviewPanels) { panel in
                            ExtensionWebviewTabChip(
                                panel: panel,
                                isSelected: extensionManager.activeWebviewPanelID == panel.id,
                                palette: palette,
                                onSelect: { extensionManager.activeWebviewPanelID = panel.id },
                                onClose: { extensionManager.closeWebviewPanel(id: panel.id) }
                            )
                            .id(panel.id)
                        }
                    }
                }
                .onChange(of: workspace.activeTabID) { newID in
                    if let newID {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            scrollProxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
                .onChange(of: extensionManager.activeWebviewPanelID) { newID in
                    if let newID {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            scrollProxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
            if editorTakesOver {
                Button {
                    triggerSmartRun()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.black)
                        .frame(width: 30, height: 26)
                        .background(Color.green.opacity(0.88))
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
                Button {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(hex: palette.foreground))
                        .frame(width: 30, height: 26)
                        .background(Color(hex: palette.currentLineBackground))
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.trailing, editorTakesOver ? 8 : 0)
        .frame(height: 36)
        .background(Color(hex: palette.headerBackground))
        .overlay(Rectangle().fill(Color(hex: palette.foreground).opacity(0.08)).frame(height: 1), alignment: .bottom)
    }

    // MARK: - Hidden Bluetooth / Magic Keyboard Shortcuts Responder
    @ViewBuilder
    private var hardwareKeyboardShortcutsHost: some View {
        ZStack {
            Button("") { presentWorkspaceDocumentPicker(.singleFile) }
                .keyboardShortcut("o", modifiers: .command)
            Button("") { saveActiveTabWithCheckpoint() }
                .keyboardShortcut("s", modifiers: .command)
            Button("") { triggerSmartRun() }
                .keyboardShortcut("r", modifiers: .command)
            Button("") { showCommandPalette = true }
                .keyboardShortcut("p", modifiers: .command)
            Button("") { toggleCommentToken += 1 }
                .keyboardShortcut("/", modifiers: .command)
            Button("") { openInlineFindBar() }
                .keyboardShortcut("f", modifiers: .command)
            Button("") {
                if showInlineFindBar {
                    stepFindMatch(forward: true)
                } else if workspace.activeTab != nil {
                    goToLineInput = ""
                    showGoToLineAlert = true
                }
            }
            .keyboardShortcut("g", modifiers: .command)
            Button("") {
                if workspace.activeTab != nil {
                    goToLineInput = ""
                    showGoToLineAlert = true
                }
            }
            .keyboardShortcut("g", modifiers: .control)
            Button("") {
                if let activeID = workspace.activeTabID {
                    workspace.closeTab(activeID)
                }
            }
            .keyboardShortcut("w", modifiers: .command)
            Button("") { workspace.reopenLastClosedTab() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("") {
                quickNewFileName = ""
                showQuickNewFileAlert = true
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("") { triggerQuickAction(.moveLineUp) }
                .keyboardShortcut(.upArrow, modifiers: .option)
            Button("") { triggerQuickAction(.moveLineDown) }
                .keyboardShortcut(.downArrow, modifiers: .option)
            if showInlineFindBar {
                Button("") {
                    showInlineFindBar = false
                    findMatchRanges = []
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            Button("") {
                withAnimation(IDEMotion.panel) {
                    showLeftExplorer.toggle()
                }
            }
            .keyboardShortcut("b", modifiers: .command)
            Button("") {
                withAnimation(IDEMotion.panel) {
                    showRightAIPanel.toggle()
                }
            }
            .keyboardShortcut("i", modifiers: .command)
            Button("") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showBottomPanel.toggle()
                }
            }
            .keyboardShortcut("j", modifiers: .command)
            Button("") { formatActiveFile() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
    }

    /// VS Code's Welcome page in one column: what to start, then the projects.
    @ViewBuilder
    private func emptyEditorPlaceholder(palette: IDEColorPalette) -> some View {
        GeometryReader { placeholderGeo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        IDECodeMarkVector(size: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            BrandWordmarkView(height: 22, inkColor: Color(hex: palette.foreground))
                            Text(preferences.tr("Soạn mã và máy trạm từ xa", "Code editor and remote workstation")
                                 + " · " + ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "7.0.0"))
                                .font(.system(size: 12))
                                .foregroundColor(Color(hex: palette.gutterForeground))
                        }
                    }

                    welcomeStartSection(palette: palette)
                    welcomeProjectsSection(palette: palette)
                    welcomeMoreSection(palette: palette)
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
                .frame(minWidth: placeholderGeo.size.width, minHeight: placeholderGeo.size.height, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { workspace.refreshAvailableWorkspaces() }
    }

    private func welcomeStartSection(palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            welcomeHeading(preferences.tr("Bắt đầu", "Start"), palette: palette)
            welcomeRow("arrow.triangle.branch",
                       preferences.tr("Clone kho GitHub", "Clone a GitHub repository"),
                       githubAuth.activeAccount.map { "@" + $0.login } ?? preferences.tr("Kết nối tài khoản", "Connect an account"),
                       palette: palette) {
                githubSheetInitialTab = githubAuth.isSignedIn ? 1 : 0
                showGitHubSheet = true
            }
            welcomeRow("folder", preferences.tr("Mở thư mục", "Open folder"),
                       preferences.tr("Dự án trên máy", "A project on this device"), palette: palette) {
                showOpenFolderHubSheet = true
            }
            welcomeRow("doc", preferences.tr("Mở tệp", "Open file"),
                       preferences.tr("Sửa một tệp lẻ", "Edit a single file"), palette: palette) {
                presentWorkspaceDocumentPicker(.singleFile)
            }
            welcomeRow("doc.zipper", preferences.tr("Nhập tệp .zip", "Import a .zip"),
                       preferences.tr("Giải nén thành dự án", "Unpack into a project"), palette: palette) {
                presentWorkspaceDocumentPicker(.zip)
            }
            welcomeRow("terminal", preferences.tr("Mở Terminal Linux", "Open the Linux terminal"),
                       terminalRowNote, palette: palette) {
                bottomTab = .terminal
                withAnimation(.easeOut(duration: 0.18)) { showBottomPanel = true }
            }
            welcomeRow("desktopcomputer", preferences.tr("Đồng bộ với máy tính", "Sync with a computer"),
                       preferences.tr("Wi-Fi / di động", "Wi-Fi / cellular"), palette: palette) {
                showPCSyncSheet = true
            }
        }
    }

    @ViewBuilder
    private func welcomeProjectsSection(palette: IDEColorPalette) -> some View {
        if !workspace.availableWorkspaces.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                welcomeHeading(preferences.tr("Dự án", "Projects"), palette: palette)
                ForEach(Array(workspace.availableWorkspaces.prefix(6)), id: \.self) { url in
                    welcomeRow("folder.fill", url.lastPathComponent, "", palette: palette) {
                        workspace.switchWorkspaceFolder(to: url)
                        liveServer.updateRootDirectory(url)
                        showLeftExplorer = true
                    }
                }
            }
        }
    }

    private func welcomeMoreSection(palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            welcomeHeading(preferences.tr("Khác", "More"), palette: palette)
            welcomeRow("command", "Command Palette", "⌘P", palette: palette) { showCommandPalette = true }
            welcomeRow("wrench.and.screwdriver", preferences.tr("Công cụ Dev", "Dev tools"), "", palette: palette) {
                showPowerToolsSheet = true
            }
            if workspace.canReopenClosedTab {
                welcomeRow("arrow.uturn.left", preferences.tr("Mở lại tab vừa đóng", "Reopen closed tab"), "⇧⌘T", palette: palette) {
                    workspace.reopenLastClosedTab()
                }
            }
            welcomeRow("gearshape", preferences.tr("Cài đặt & Thông tin", "Settings & Info", zh: "设置与信息", ja: "設定と情報", ko: "설정 및 정보", ru: "Настройки", es: "Ajustes"), "", palette: palette) {
                showSettingsSheet = true
            }
            Menu {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        preferences.appLanguage = lang
                    } label: {
                        if preferences.appLanguage == lang {
                            Label("\(lang.shortBadge) — \(lang.displayName(in: preferences.appLanguage))", systemImage: "checkmark")
                        } else {
                            Text("\(lang.shortBadge) — \(lang.displayName(in: preferences.appLanguage))")
                        }
                    }
                }
            } label: {
                welcomeRowLabel("globe", preferences.appLanguage.displayName(in: preferences.appLanguage), "", palette: palette)
            }
        }
    }

    private func welcomeHeading(_ title: String, palette: IDEColorPalette) -> some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(Color(hex: palette.foreground))
            .padding(.bottom, 4)
    }

    /// "Sets up the VM first" only while there is no installed VM (it still said so after the install: device
    /// test 2026-12-09). Read when the welcome screen is built, which happens again once the setup sheet closes.
    private var terminalRowNote: String {
        if let vm = VirtualMachineService.shared.primary, vm.installed {
            return vm.name
        }
        return preferences.tr("Cài máy ảo lần đầu", "Sets up the VM first")
    }

    private func welcomeRow(_ icon: String, _ title: String, _ detail: String, palette: IDEColorPalette,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            welcomeRowLabel(icon, title, detail, palette: palette)
        }
        .buttonStyle(.plain)
    }

    private func welcomeRowLabel(_ icon: String, _ title: String, _ detail: String, palette: IDEColorPalette) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundColor(Color(hex: palette.accent))
                .frame(width: 22)
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(Color(hex: palette.accent))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 6)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundColor(Color(hex: palette.gutterForeground))
                .lineLimit(1)
        }
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }

    // MARK: - Actions & Intelligence Wiring
    private func applyCompletionCandidate(_ item: CompletionCandidate) {
        intelligence.recordAcceptedCompletion(item.label)
        let nextToken = (completionRequest?.token ?? 0) + 1
        completionRequest = CompletionReplacementRequest(
            token: nextToken,
            range: item.replaceRange,
            replacement: item.insertText,
            cursorOffset: item.cursorOffsetInInsert
        )
        intelligence.clearCompletions()
    }

    private func triggerJumpToLine(_ line: Int) {
        let nextToken = (jumpRequest?.token ?? 0) + 1
        jumpRequest = JumpToLineRequest(token: nextToken, line: line)
    }

    private func triggerSelectRange(_ range: NSRange) {
        let nextToken = (selectRangeRequest?.token ?? 0) + 1
        selectRangeRequest = SelectRangeRequest(token: nextToken, range: range)
    }

    private func triggerQuickAction(_ kind: EditorQuickActionKind) {
        let nextToken = (quickActionRequest?.token ?? 0) + 1
        quickActionRequest = EditorQuickActionRequest(token: nextToken, kind: kind)
    }

    private func cursorLineAndColumn(in text: String, location: Int) -> (line: Int, column: Int) {
        let utf16 = text.utf16
        let clamped = max(0, min(location, utf16.count))
        var line = 1
        var col = 1
        var idx = utf16.startIndex
        var remaining = clamped
        while remaining > 0, idx < utf16.endIndex {
            if utf16[idx] == 10 {
                line += 1
                col = 1
            } else {
                col += 1
            }
            idx = utf16.index(after: idx)
            remaining -= 1
        }
        return (line, col)
    }

    private func mergedHighlightedRanges(for tab: OpenTab) -> [HighlightedRange] {
        let docLen = (tab.content as NSString).length
        var ranges = intelligence.makeRunestoneHighlightedRanges(enabled: preferences.enableLiveDiagnostics).filter {
            $0.range.location >= 0 && $0.range.length > 0 && $0.range.upperBound <= docLen
        }
        guard showInlineFindBar, !findMatchRanges.isEmpty else { return ranges }
        for (idx, range) in findMatchRanges.enumerated() {
            guard range.location >= 0, range.length > 0, range.upperBound <= docLen else { continue }
            let isCurrent = (idx == currentFindMatchIndex)
            let color = isCurrent
                ? UIColor.systemOrange.withAlphaComponent(0.48)
                : UIColor.systemYellow.withAlphaComponent(0.22)
            ranges.append(
                HighlightedRange(
                    id: "find_\(idx)_\(range.location)",
                    range: range,
                    color: color,
                    cornerRadius: 3
                )
            )
        }
        return ranges
    }

    private func openInlineFindBar() {
        withAnimation(.easeInOut(duration: 0.16)) {
            showInlineFindBar = true
        }
        if !findQuery.isEmpty {
            recomputeFindMatches(jumpToFirst: true)
        }
    }

    private func recomputeFindMatches(in explicitCode: String? = nil, jumpToFirst: Bool) {
        guard let tab = workspace.activeTab else {
            findMatchRanges = []
            currentFindMatchIndex = 0
            return
        }
        let code = explicitCode ?? tab.content
        guard !findQuery.isEmpty else {
            findMatchRanges = []
            currentFindMatchIndex = 0
            return
        }
        let nsText = code as NSString
        let docLen = nsText.length
        let options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        var matches: [NSRange] = []
        var searchLocation = 0
        let maxMatches = 500

        while searchLocation < docLen, matches.count < maxMatches {
            let searchRange = NSRange(location: searchLocation, length: docLen - searchLocation)
            let found = nsText.range(of: findQuery, options: options, range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            matches.append(found)
            searchLocation = found.upperBound
        }

        findMatchRanges = matches
        guard !matches.isEmpty else {
            currentFindMatchIndex = 0
            return
        }

        if let minLoc = findAdvanceMinLocation {
            findAdvanceMinLocation = nil
            currentFindMatchIndex = matches.firstIndex(where: { $0.location >= minLoc }) ?? 0
            triggerSelectRange(matches[currentFindMatchIndex])
        } else if jumpToFirst {
            let cursor = tab.selectedRangeLocation
            currentFindMatchIndex = matches.firstIndex(where: { $0.location >= cursor }) ?? 0
            triggerSelectRange(matches[currentFindMatchIndex])
        } else {
            currentFindMatchIndex = max(0, min(currentFindMatchIndex, matches.count - 1))
        }
    }

    private func stepFindMatch(forward: Bool) {
        guard !findQuery.isEmpty else { return }
        if findMatchRanges.isEmpty {
            recomputeFindMatches(jumpToFirst: true)
            return
        }
        let count = findMatchRanges.count
        if forward {
            currentFindMatchIndex = (currentFindMatchIndex + 1) % count
        } else {
            currentFindMatchIndex = (currentFindMatchIndex - 1 + count) % count
        }
        triggerSelectRange(findMatchRanges[currentFindMatchIndex])
    }

    private func replaceCurrentFindMatch() {
        guard !findMatchRanges.isEmpty,
              let tab = workspace.activeTab,
              currentFindMatchIndex >= 0,
              currentFindMatchIndex < findMatchRanges.count else { return }
        let targetRange = findMatchRanges[currentFindMatchIndex]
        let docLen = (tab.content as NSString).length
        guard targetRange.location >= 0, targetRange.upperBound <= docLen else {
            recomputeFindMatches(jumpToFirst: false)
            return
        }
        findAdvanceMinLocation = targetRange.location + (replaceQuery as NSString).length
        let nextToken = (completionRequest?.token ?? 0) + 1
        completionRequest = CompletionReplacementRequest(
            token: nextToken,
            range: targetRange,
            replacement: replaceQuery,
            cursorOffset: (replaceQuery as NSString).length
        )
    }

    private func replaceAllFindMatches() {
        guard !findQuery.isEmpty, let tab = workspace.activeTab else { return }
        findAdvanceMinLocation = nil
        let nsText = tab.content as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let options: NSString.CompareOptions = findCaseSensitive ? [] : [.caseInsensitive]
        let updated = nsText.replacingOccurrences(of: findQuery, with: replaceQuery, options: options, range: fullRange)
        guard updated != tab.content else { return }
        let nextToken = (completionRequest?.token ?? 0) + 1
        completionRequest = CompletionReplacementRequest(
            token: nextToken,
            range: fullRange,
            replacement: updated,
            cursorOffset: min((updated as NSString).length, tab.selectedRangeLocation)
        )
        findMatchRanges = []
        currentFindMatchIndex = 0
    }

    private func refreshIntelligenceForActiveTab() {
        guard let active = workspace.activeTab else {
            intelligence.diagnostics = []
            intelligence.symbols = []
            intelligence.activeBreadcrumbSymbol = nil
            return
        }
        intelligence.scheduleAnalysis(
            code: active.content,
            language: active.language,
            fileName: active.title,
            cursorLocation: active.selectedRangeLocation,
            diagnosticsEnabled: preferences.enableLiveDiagnostics,
            sshService: sshService
        )
    }

    private func scheduleDebouncedSaveSideEffects(fileURL: URL, content: String) {
        pendingSavedTabs[fileURL.standardizedFileURL] = content
        pendingSaveSideEffectTask?.cancel()
        let delayNs: UInt64 = 550_000_000
        pendingSaveSideEffectTask = Task { @MainActor () -> Void in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            flushPendingSaveSideEffects()
        }
    }

    /// The sidebar (Explorer, Search, Git, SSH, extensions): beside the editor when docked, else a drawer over it.
    /// Docked, opening a file or a sheet leaves it open (VS Code's side bar); floating, it gets out of the way.
    private func explorerDrawer(docked: Bool, canDock: Bool) -> some View {
        let hide: () -> Void = { if !docked { showLeftExplorer = false } }
        return LeftExplorerDrawer(
            workspace: workspace,
            preferences: preferences,
            liveServer: liveServer,
            gitService: gitService,
            sshService: sshService,
            extStore: extStore,
            timelineService: timelineService,
            pcSync: pcSyncService,
            onInsertSnippet: { snippetBody in
                insertTextIntoActiveTab(snippetBody)
            },
            onOpenExtensionsManager: {
                hide()
                showExtensionsSheet = true
            },
            onOpenTheosBuilder: {
                hide()
                showTheosBuilderSheet = true
            },
            onOpenXtoolBuilder: {
                hide()
                showXtoolBuilderSheet = true
            },
            onRequestOpenSingleFile: {
                presentWorkspaceDocumentPicker(.singleFile)
            },
            onRequestOpenFolder: {
                hide()
                showOpenFolderHubSheet = true
            },
            onRequestImportZip: {
                presentWorkspaceDocumentPicker(.zip)
            },
            onOpenPCSyncSheet: {
                hide()
                showPCSyncSheet = true
            },
            onOpenLiveShareSheet: {
                hide()
                liveServer.updateBackgroundKeepAlive(enabled: preferences.keepServerInBackground)
                showLiveShareSheet = true
            },
            onOpenPowerToolsSheet: {
                hide()
                showPowerToolsSheet = true
            },
            onOpenGitHubSheet: { tab in
                hide()
                githubSheetInitialTab = tab
                showGitHubSheet = true
            },
            onJumpToSearchHit: { url, line in
                workspace.openFile(at: url)
                hide()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    triggerJumpToLine(line)
                }
            },
            onOpenSettings: {
                hide()
                showSettingsSheet = true
            },
            onCloseDrawer: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showLeftExplorer = false
                }
            },
            initialActivity: explorerActivity,
            isDocked: docked,
            onToggleDock: canDock ? { withAnimation(IDEMotion.panel) { dockExplorer.toggle() } } : nil
        )
    }

    /// The window split for `size` (see IDELayoutPlan).
    private func layoutPlan(_ size: CGSize) -> IDELayoutPlan {
        IDELayoutPlan(size: size, regularWidth: horizontalSizeClass == .regular, dockExplorer: dockExplorer,
                      explorerOpen: showLeftExplorer, explorerPreferredWidth: explorerPreferredWidth,
                      agentOpen: showRightAIPanel, agentRatio: rightAIPanelRatio)
    }

    /// Drag to resize the docked explorer; double tap for the default width.
    private func explorerResizeHandle(plan: IDELayoutPlan, palette: IDEColorPalette) -> some View {
        Rectangle()
            .fill(Color(hex: palette.headerBackground))
            .frame(width: IDELayoutPlan.explorerHandleWidth)
            .overlay(Capsule().fill(Color(hex: palette.gutterForeground).opacity(0.55)).frame(width: 3, height: 34))
            .overlay(Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1), alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartExplorerWidth == nil { dragStartExplorerWidth = plan.explorerWidth }
                        let base = dragStartExplorerWidth ?? plan.explorerWidth
                        // Whole points, and only when it moved (each change re-lays out the editor).
                        let next = min(max(base + value.translation.width, IDELayoutPlan.explorerMinWidth),
                                       IDELayoutPlan.explorerMaxWidth).rounded()
                        if next != explorerPreferredWidth { explorerPreferredWidth = next }
                    }
                    .onEnded { _ in
                        dragStartExplorerWidth = nil
                        UserDefaults.standard.set(Double(explorerPreferredWidth), forKey: "3012.layout.explorerWidth")
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.18)) { explorerPreferredWidth = IDELayoutPlan.explorerDefaultWidth }
                UserDefaults.standard.removeObject(forKey: "3012.layout.explorerWidth")
            }
            .accessibilityLabel(preferences.tr("Đổi độ rộng Explorer", "Resize the explorer"))
    }

    private func flushPendingSaveSideEffects() {
        pendingSaveSideEffectTask?.cancel()
        pendingSaveSideEffectTask = nil
        let batch = pendingSavedTabs
        guard !batch.isEmpty else { return }
        pendingSavedTabs.removeAll()
        for (url, content) in batch {
            sshService.syncSavedLocalMirrorIfNeeded(localURL: url, content: content)
            if let active = workspace.activeTab, active.fileURL.standardizedFileURL == url {
                intelligence.scheduleAnalysis(
                    code: content,
                    language: active.language,
                    fileName: active.title,
                    cursorLocation: active.selectedRangeLocation,
                    diagnosticsEnabled: preferences.enableLiveDiagnostics,
                    sshService: sshService
                )
            }
        }
        liveServer.notifyFileChanged()
        Task { @MainActor () -> Void in
            await gitService.refreshStatus(workspaceRoot: workspace.rootURL, sshService: sshService)
        }
    }

    private func applyFormatOnSaveIfEnabled() {
        guard preferences.formatOnSave, let active = workspace.activeTab else { return }
        let tabID = active.id
        let original = active.content
        let formatted = CodeFormatterService.formatOfflineSynchronously(
            original,
            language: active.language,
            tabWidth: preferences.tabWidth
        )
        if formatted != original {
            let docLen = (original as NSString).length
            let nextToken = (completionRequest?.token ?? 0) + 1
            completionRequest = CompletionReplacementRequest(
                token: nextToken,
                range: NSRange(location: 0, length: docLen),
                replacement: formatted,
                cursorOffset: min(active.selectedRangeLocation, (formatted as NSString).length)
            )
            workspace.updateActiveContent(formatted, autoSave: true)
        }
        if sshService.isConnected {
            let lang = active.language
            let width = preferences.tabWidth
            let baselineText = formatted
            Task { @MainActor () -> Void in
                let remoteFormatted = await CodeFormatterService.format(
                    baselineText,
                    language: lang,
                    tabWidth: width,
                    sshService: sshService
                )
                guard let current = workspace.activeTab,
                      current.id == tabID,
                      current.content == baselineText,
                      remoteFormatted != baselineText else { return }
                let docLen = (current.content as NSString).length
                let nextToken = (completionRequest?.token ?? 0) + 1
                completionRequest = CompletionReplacementRequest(
                    token: nextToken,
                    range: NSRange(location: 0, length: docLen),
                    replacement: remoteFormatted,
                    cursorOffset: min(current.selectedRangeLocation, (remoteFormatted as NSString).length)
                )
                workspace.updateActiveContent(remoteFormatted, autoSave: true)
            }
        }
    }

    private func saveActiveTabWithCheckpoint() {
        flushPendingSaveSideEffects()
        applyFormatOnSaveIfEnabled()
        workspace.saveActiveTab()
        flushPendingSaveSideEffects()
        if let active = workspace.activeTab {
            timelineService.recordSnapshot(for: active.fileURL, content: active.content, label: "Saved")
        }
        refreshIntelligenceForActiveTab()
    }

    private func exportWorkspaceAsZipAndShare() {
        flushPendingSaveSideEffects()
        workspace.saveAllTabs()
        if let zipURL = timelineService.exportProjectZip(
            workspaceRoot: workspace.rootURL,
            preferredArchiveName: workspace.workspaceDisplayName
        ) {
            NativeDocumentPickerPresenter.shared.presentShareSheet(for: zipURL)
        }
    }

    private func presentWorkspaceDocumentPicker(_ mode: WorkspaceDocumentPickerMode, delay: TimeInterval = 0.08) {
        if mode == .folder {
            showOpenFolderHubSheet = true
            return
        }
        NativeDocumentPickerPresenter.shared.presentResourcePicker(
            mode: mode,
            initialDelay: delay
        ) { resources in
            guard !resources.isEmpty else { return }
            switch mode {
            case .singleFile:
                workspace.openExternalSingleFiles(from: resources)
                liveServer.updateRootDirectory(workspace.rootURL)
            case .folder:
                let first = resources[0]
                workspace.switchWorkspaceFolder(to: first.url, hasSecurityScope: first.hasSecurityScope)
                liveServer.updateRootDirectory(workspace.rootURL)
            case .zip:
                let first = resources[0]
                if workspace.importAndOpenZip(from: first.url, hasSecurityScope: first.hasSecurityScope) {
                    liveServer.updateRootDirectory(workspace.rootURL)
                }
            case .themeJSON, .folderFilesCopy:
                break
            }
        }
    }

    private func currentDiagnosticsSummary() -> String {
        intelligence.diagnostics.prefix(20).map {
            "Line \($0.line) [\($0.severity == .error ? "ERROR" : "WARN")]: \($0.message)"
        }.joined(separator: "\n")
    }

    private func currentGitDiffSummary() -> String {
        gitService.changedFiles.prefix(20).map {
            "\($0.statusBadge) \($0.relativePath) (+\($0.addedLines)/-\($0.removedLines))"
        }.joined(separator: "\n")
    }

    private func agentExistingFileReader(_ relPath: String) -> String? {
        if relPath.hasPrefix("@find:") {
            let query = String(relPath.dropFirst("@find:".count))
            let result = AgentTools.findFiles(query, in: workspace.rootURL, limit: 12)
            return result.hasPrefix("Không tìm thấy") ? nil : result
        }
        guard WorkspaceManager.isSafeRelativeSyncPath(relPath) else { return nil }
        let clean = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let url = workspace.rootURL.appendingPathComponent(clean)
        let rootCanon = WorkspaceManager.canonicalPath(workspace.rootURL)
        let targetCanon = WorkspaceManager.canonicalPath(url)
        guard targetCanon.hasPrefix(rootCanon + "/") else { return nil }
        if let tab = workspace.openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) {
            return tab.content
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func fixDiagnosticWithAgent(_ diag: EditorDiagnostic) {
        guard let active = workspace.activeTab else { return }
        withAnimation(IDEMotion.panel) {
            showRightAIPanel = true
        }
        let relPath = workspace.relativePath(for: active.fileURL)
        let prompt = "/fix Hãy sửa lỗi sau tại dòng \(diag.line) trong file \(relPath): \"\(diag.message)\". Đề xuất bản sửa hoàn chỉnh bằng <file_edit>."
        let diags = currentDiagnosticsSummary()
        let gitDiff = currentGitDiffSummary()
        Task {
            await aiService.sendPrompt(
                userPrompt: prompt,
                workspaceTree: workspace.workspaceSummaryTree(),
                activeFilePath: relPath,
                activeFileContent: active.content,
                selectedSnippet: workspace.selectedSnippetInActiveTab(),
                lastConsoleOutput: runner.consoleOutput,
                diagnosticsSummary: diags,
                gitDiffSummary: gitDiff,
                existingFileReader: { rel in
                    agentExistingFileReader(rel)
                }
            )
        }
    }

    private func fixRawErrorWithAgent(_ rawError: String) {
        let active = workspace.activeTab
        let relPath = active.map { workspace.relativePath(for: $0.fileURL) }
        withAnimation(IDEMotion.panel) {
            showRightAIPanel = true
        }
        let targetNote = relPath.map { "File hiện tại: \($0)\n" } ?? ""
        let prompt = "/fix \(targetNote)Hãy phân tích lỗi bên dưới, tìm nguyên nhân gốc rễ và sửa hoàn chỉnh bằng <file_edit>:\n```\n\(rawError)\n```"
        let diags = currentDiagnosticsSummary()
        let gitDiff = currentGitDiffSummary()
        Task {
            await aiService.sendPrompt(
                userPrompt: prompt,
                workspaceTree: workspace.workspaceSummaryTree(),
                activeFilePath: relPath,
                activeFileContent: active?.content,
                selectedSnippet: workspace.selectedSnippetInActiveTab(),
                lastConsoleOutput: runner.consoleOutput,
                diagnosticsSummary: diags,
                gitDiffSummary: gitDiff,
                existingFileReader: { rel in
                    agentExistingFileReader(rel)
                }
            )
        }
    }

    private func runSelectionAIAction(slashCommand: String, instruction: String) {
        guard let active = workspace.activeTab else { return }
        let relPath = workspace.relativePath(for: active.fileURL)
        let snippet = workspace.selectedSnippetInActiveTab()
        withAnimation(IDEMotion.panel) {
            showRightAIPanel = true
        }
        let prompt = "\(slashCommand) @selection (trong \(relPath))\n\(instruction)"
        let diags = currentDiagnosticsSummary()
        let gitDiff = currentGitDiffSummary()
        Task {
            await aiService.sendPrompt(
                userPrompt: prompt,
                workspaceTree: workspace.workspaceSummaryTree(),
                activeFilePath: relPath,
                activeFileContent: active.content,
                selectedSnippet: snippet,
                lastConsoleOutput: runner.consoleOutput,
                diagnosticsSummary: diags,
                gitDiffSummary: gitDiff,
                existingFileReader: { rel in
                    agentExistingFileReader(rel)
                }
            )
        }
    }

    private func isTheosBuildContext(activeTab: OpenTab) -> Bool {
        let ext = activeTab.fileURL.pathExtension.lowercased()
        if ["x", "xm", "xi", "xmi"].contains(ext) {
            return true
        }
        return theosService.resolveTheosProjectRoot(
            activeFileURL: activeTab.fileURL,
            workspaceRoot: workspace.rootURL
        ) != nil
    }

    private func isXtoolBuildContext(activeTab: OpenTab) -> Bool {
        let lowerName = activeTab.fileURL.lastPathComponent.lowercased()
        if lowerName == "xtool.yml" {
            return true
        }
        if lowerName == "package.swift" && xtoolService.isXtoolWorkspace(workspace.rootURL) {
            return true
        }
        return activeTab.language == .swift && xtoolService.isXtoolWorkspace(workspace.rootURL)
    }

    private func triggerSmartRun() {
        flushPendingSaveSideEffects()
        applyFormatOnSaveIfEnabled()
        workspace.saveActiveTab()
        flushPendingSaveSideEffects()
        guard let active = workspace.activeTab else { return }

        if isTheosBuildContext(activeTab: active) {
            if (theosService.buildMode == .directVPSTerminal || theosService.buildMode == .privateSSHVPS) && !sshService.isConnected {
                showSSHQuickSheet = true
                return
            }
            if theosService.buildMode == .communityServer && !theosService.hasAcceptedPrivacyConsent {
                showTheosBuilderSheet = true
                return
            }
            let targetTheosRoot = theosService.resolveTheosProjectRoot(
                activeFileURL: active.fileURL,
                workspaceRoot: workspace.rootURL
            ) ?? workspace.rootURL
            workspace.saveAllTabs()
            bottomTab = (theosService.buildMode == .directVPSTerminal) ? .terminal : .output
            withAnimation { showBottomPanel = true }
            theosService.startBuild(
                workspaceRoot: targetTheosRoot,
                sshService: sshService,
                runner: runner,
                workspace: workspace,
                onWorkspaceChanged: { [weak workspace] in
                    workspace?.reloadTree()
                }
            )
            return
        }

        if isXtoolBuildContext(activeTab: active) {
            if xtoolService.buildMode == .privateSSHVPS && !sshService.isConnected {
                showXtoolBuilderSheet = true
                return
            }
            workspace.saveAllTabs()
            bottomTab = .output
            withAnimation { showBottomPanel = true }
            xtoolService.startBuild(
                workspaceRoot: workspace.rootURL,
                sshService: sshService,
                runner: runner,
                onWorkspaceChanged: { [weak workspace] in
                    workspace?.reloadTree()
                }
            )
            return
        }

        if active.language == .markdown {
            markdownMode = (markdownMode == .preview) ? .editor : .preview
            return
        }

        // Real toolchains in the terminal: the open script, or the project it belongs to.
        let isWebPage = active.language == .html || active.language == .css || active.language == .scss
        refreshRunPlans()
        if canRunInTerminal, let plan = runPlans.first, !isWebPage || plan.id.hasPrefix("npm:") {
            workspace.saveAllTabs()
            runInTerminal(plan)
            return
        }

        if isWebPage {
            if !liveServer.isRunning {
                // Split Preview runs in-app; keep-alive activates lazily on Safari/Share
                liveServer.start(serving: workspace.rootURL, keepAliveInBackground: false)
            } else {
                liveServer.notifyFileChanged()
            }
            bottomTab = .livePreview
            withAnimation { showBottomPanel = true }
        } else {
            bottomTab = .output
            withAnimation { showBottomPanel = true }
            Task { @MainActor () -> Void in
                await runner.runCode(code: active.content, language: active.language, fileName: active.title, sshService: sshService)
            }
        }
    }

    /// The terminal can run files it can see: projects, Cityiscoding/root and the app's Documents.
    private var canRunInTerminal: Bool {
        guard AlpineRuntimeService.shared.isAvailable, !sshService.isConnected, let url = workspace.activeTab?.fileURL else { return false }
        let path = url.standardizedFileURL.path
        let folders = [FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
                       AlpineRuntimeService.shared.workspaceHostDirectory,
                       VirtualMachineService.shared.linuxHomeDirectory]
        return folders.contains { path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    private func refreshRunPlans() {
        guard canRunInTerminal, let active = workspace.activeTab else {
            runPlans = []
            return
        }
        runPlans = ProjectRunDetector.plans(activeFile: active.fileURL, projectRoot: workspace.rootURL)
    }

    /// Runs in one reused "Run" terminal tab (Ctrl+C stops the previous run first).
    private func runInTerminal(_ plan: RunPlan) {
        bottomTab = .terminal
        withAnimation { showBottomPanel = true }
        let manager = AlpineTerminalManager.shared
        let folder = AlpineRuntimeService.shared.guestPath(for: plan.directory)
        let line = "cd \(VMGuestSSH.quote(folder)) && \(plan.command)"
        if let id = runSessionID, let session = manager.sessions.first(where: { $0.id == id }) {
            manager.selectedID = id
            session.runAgain(line)
        } else {
            let session = manager.newSession(cwd: folder)
            session.title = "▶ Run"
            session.typeWhenReady(line)
            runSessionID = session.id
        }
    }

    private func runInOutputPanel() {
        guard let active = workspace.activeTab else { return }
        workspace.saveActiveTab()
        bottomTab = .output
        withAnimation { showBottomPanel = true }
        Task { @MainActor () -> Void in
            await runner.runCode(code: active.content, language: active.language, fileName: active.title, sshService: sshService)
        }
    }

    private func formatActiveFile() {
        guard let active = workspace.activeTab else { return }
        let tabID = active.id
        let originalContent = active.content
        let lang = active.language
        let width = preferences.tabWidth
        Task { @MainActor () -> Void in
            let formatted = await CodeFormatterService.format(
                originalContent,
                language: lang,
                tabWidth: width,
                sshService: sshService
            )
            guard let current = workspace.activeTab,
                  current.id == tabID,
                  current.content == originalContent,
                  formatted != originalContent else { return }
            let docLen = (originalContent as NSString).length
            let nextToken = (completionRequest?.token ?? 0) + 1
            completionRequest = CompletionReplacementRequest(
                token: nextToken,
                range: NSRange(location: 0, length: docLen),
                replacement: formatted,
                cursorOffset: min(current.selectedRangeLocation, (formatted as NSString).length)
            )
            refreshIntelligenceForActiveTab()
        }
    }

    private func checkSyntaxAndLSPDiagnostics() {
        guard let active = workspace.activeTab else { return }
        bottomTab = .problems
        withAnimation { showBottomPanel = true }
        intelligence.scheduleAnalysis(
            code: active.content,
            language: active.language,
            fileName: active.title,
            cursorLocation: active.selectedRangeLocation,
            diagnosticsEnabled: true,
            sshService: sshService
        )
    }

    private func insertTextIntoActiveTab(_ snippet: String) {
        guard let active = workspace.activeTab else { return }
        if active.language == .markdown && markdownMode == .preview {
            markdownMode = .editor
        }
        let ns = active.content as NSString
        let loc = min(max(0, active.selectedRangeLocation), ns.length)
        let len = min(max(0, active.selectedRangeLength), ns.length - loc)
        let nextToken = (completionRequest?.token ?? 0) + 1
        completionRequest = CompletionReplacementRequest(
            token: nextToken,
            range: NSRange(location: loc, length: len),
            replacement: snippet,
            cursorOffset: (snippet as NSString).length
        )
        refreshIntelligenceForActiveTab()
    }

    private func buildPaletteCommands() -> [(title: String, icon: String, action: () -> Void)] {
        var extensionCommands: [(title: String, icon: String, action: () -> Void)] = [
            (preferences.tr("Extensions: Quản lý & nhập .vsix", "Extensions: Manage & import .vsix"), "puzzlepiece.extension", { showExtensionsSheet = true })
        ]
        for ext in extensionManager.installed where ext.enabled && ext.hasMain {
            for command in ext.commands {
                extensionCommands.append((ext.displayName + ": " + command.title, "puzzlepiece.extension", {
                    let file = workspace.activeTab?.fileURL
                    Task { await extensionManager.runCommand(command, of: ext, activeFile: file, workspaceRoot: workspace.rootURL) }
                }))
            }
        }
        let base: [(title: String, icon: String, action: () -> Void)] = [
            (preferences.tr("Chạy File hiện tại (Cmd+R)", "Run Active File (Cmd+R)"), "play.fill", { triggerSmartRun() }),
            (preferences.tr("Lưu File & Tạo Mốc Lịch Sử (Cmd+S)", "Save File & Record Snapshot (Cmd+S)"), "externaldrive.badge.checkmark", { saveActiveTabWithCheckpoint() }),
            (preferences.tr("Đi tới Symbol Outline trong File", "Go to Symbol Outline in File"), "list.bullet.indent", {
                if workspace.activeTab != nil { showSymbolOutlineSheet = true }
            }),
            (preferences.tr("Tìm kiếm & Thay thế trong File (Cmd+F)", "Find & Replace in File (Cmd+F)"), "magnifyingglass", { openInlineFindBar() }),
            (preferences.tr("Đi tới dòng (Go to Line) (Ctrl+G)", "Go to Line (Ctrl+G)"), "arrow.right.to.line", {
                if workspace.activeTab != nil {
                    goToLineInput = ""
                    showGoToLineAlert = true
                }
            }),
            (preferences.tr("Mở lại Tab vừa đóng (Cmd+Shift+T)", "Reopen Closed Tab (Cmd+Shift+T)"), "arrow.uturn.left.circle", { workspace.reopenLastClosedTab() }),
            (preferences.tr("Ghim / Bỏ ghim Tab đang mở", "Pin / Unpin Active Tab"), "pin", {
                if let activeID = workspace.activeTabID {
                    workspace.togglePinTab(activeID)
                }
            }),
            (preferences.tr("Đẩy dòng hiện tại lên trên (Alt+↑)", "Move Current Line Up (Alt+↑)"), "arrow.up.to.line", { triggerQuickAction(.moveLineUp) }),
            (preferences.tr("Đẩy dòng hiện tại xuống dưới (Alt+↓)", "Move Current Line Down (Alt+↓)"), "arrow.down.to.line", { triggerQuickAction(.moveLineDown) }),
            (preferences.tr("Mở Lịch sử Phiên bản File (Timeline)", "Open File Version Timeline (Restore Snapshot)"), "clock.arrow.circlepath", {
                if workspace.activeTab != nil { showTimelineSheet = true }
            }),
            (preferences.tr("Chế độ Toàn Màn Hình (Full-Screen Zen)", "Toggle Full-Screen Zen Mode"), "arrow.up.left.and.arrow.down.right", {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isFullScreenZenMode.toggle()
                }
            }),
            (preferences.tr("Bật/tắt Chú thích dòng (Cmd+/)", "Toggle Line Comment (Cmd+/)"), "number", { toggleCommentToken += 1 }),
            (preferences.tr("Bật/tắt Gợi ý Code thông minh", "Toggle Live Code Autocomplete") + " (\(preferences.enableCodeCompletion ? "ON" : "OFF"))", "text.cursor", {
                preferences.enableCodeCompletion.toggle()
            }),
            (preferences.tr("Bật/tắt Báo lỗi trực tiếp", "Toggle Inline Error Highlighting") + " (\(preferences.enableLiveDiagnostics ? "ON" : "OFF"))", "exclamationmark.triangle", {
                preferences.enableLiveDiagnostics.toggle()
            }),
            (preferences.tr("Mở Theme Studio (Tự chỉnh màu Code & App)", "Open Theme Studio (Customize Code & App Colors)"), "paintpalette", {
                showThemeStudioDirect = true
            }),
            (preferences.tr("Chọn Ngôn ngữ Code (64 Ngôn ngữ / Auto)", "Select Code Language Mode (64 Languages / Auto-Detect)"), "chevron.left.forwardslash.chevron.right", {
                if workspace.activeTab != nil { showLanguagePickerSheet = true }
            }),
            (preferences.tr("Format Document theo Ngôn ngữ (Cmd+Shift+F)", "Format Document by Language (Cmd+Shift+F)"), "text.alignleft", { formatActiveFile() }),
            (preferences.tr("Bật/tắt Tự động Format khi Lưu & Chạy", "Toggle Auto-Format on Save & Run") + " (\(preferences.formatOnSave ? "ON" : "OFF"))", "arrow.triangle.2.circlepath", {
                preferences.formatOnSave.toggle()
            }),
            (preferences.tr("Xem Problems & Báo lỗi trực tiếp", "Show Problems & Inline Diagnostics"), "checklist", { checkSyntaxAndLSPDiagnostics() }),
            (preferences.tr("Treo Bot Telegram & Chạy Ngầm Terminal 24/7 (Trên Máy)", "24/7 Background Terminal & Telegram Bot Runner (On-Device)"), "waveform.path.ecg", { showDaemonManagerSheet = true }),
            (preferences.tr("Tạo & Build Theos Tweak / Mod Menu (.deb / .dylib)", "Build Theos Tweak / Mod Menu (.deb / .dylib)"), "hammer.fill", { showTheosBuilderSheet = true }),
            (preferences.tr("xtool Studio — Build SwiftUI .ipa & Nhúng .dylib", "xtool Studio — Build SwiftUI .ipa & Inject .dylib"), "cube.transparent.fill", { showXtoolBuilderSheet = true }),
            (preferences.tr("Mở File lẻ trên máy (File)... (Cmd+O)", "Open File on Device (File)... (Cmd+O)"), "arrow.up.doc", {
                presentWorkspaceDocumentPicker(.singleFile, delay: 0.35)
            }),
            (preferences.tr("Mở Thư mục trên máy (Folder)...", "Open Folder on Device (Folder)..."), "folder.badge.plus", {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showOpenFolderHubSheet = true
                }
            }),
            (preferences.tr("Nhập & Tự giải nén File .zip...", "Import & Auto-Extract .zip Archive..."), "doc.zipper", {
                presentWorkspaceDocumentPicker(.zip, delay: 0.35)
            }),
            (preferences.tr("Đồng bộ 2 chiều PC <-> Mobile (Wi-Fi / 4G)", "2-Way PC <-> Mobile Sync (Wi-Fi / 4G)"), "desktopcomputer", {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showPCSyncSheet = true
                }
            }),
            (preferences.tr("GitHub: Tài khoản, Clone Private Repo & Publish", "GitHub: Account, Clone Private Repo & Publish"), "arrow.triangle.branch", {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    githubSheetInitialTab = githubAuth.isSignedIn ? 1 : 0
                    showGitHubSheet = true
                }
            }),
            (preferences.tr("Chia sẻ Link Live Preview (:\(liveServer.port))", "Share Live Preview Link (:\(liveServer.port))"), "dot.radiowaves.left.and.right", {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    if !liveServer.isRunning {
                        liveServer.start(serving: workspace.rootURL, keepAliveInBackground: preferences.keepServerInBackground)
                    } else if preferences.keepServerInBackground {
                        liveServer.updateBackgroundKeepAlive(enabled: true)
                    }
                    liveServer.refreshLANAddress()
                    showLiveShareSheet = true
                }
            }),
            (preferences.tr("Bộ Công Cụ Dev (CP Judge / API / .env / Color)", "Developer Power Tools (CP Judge / API / .env / Color)"), "wrench.and.screwdriver.fill", {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showPowerToolsSheet = true
                }
            }),
            (preferences.tr("Xuất Dự án ra File .zip", "Export Project Workspace as .zip"), "square.and.arrow.up", { exportWorkspaceAsZipAndShare() }),
            (preferences.tr("Mở Live Server localhost:\(liveServer.port) trên Safari", "Open Live Server localhost:\(liveServer.port) in Safari"), "safari", {
                if !liveServer.isRunning {
                    liveServer.start(serving: workspace.rootURL, keepAliveInBackground: preferences.keepServerInBackground)
                } else if preferences.keepServerInBackground {
                    liveServer.updateBackgroundKeepAlive(enabled: true)
                }
                liveServer.openInSafari()
            }),
            (preferences.tr("Đóng/mở Xterm / SSH PTY Terminal (Cmd+J)", "Toggle Xterm / SSH PTY Terminal (Cmd+J)"), "terminal", {
                bottomTab = .terminal
                withAnimation { showBottomPanel.toggle() }
            }),
            (preferences.tr("Gắn Terminal Linux VPS & Mở Dự Án SSH (0 Upload)", "Attach Linux VPS Terminal & Mount SSH Project"), "server.rack", {
                showSSHQuickSheet = true
            }),
            (preferences.tr("Đóng/mở Coding Agent Panel (Cmd+I)", "Toggle Coding Agent Panel (Cmd+I)"), "cpu", {
                withAnimation { showRightAIPanel.toggle() }
            }),
            (preferences.tr("Ngôn ngữ Giao diện & Tác giả (\(IDEAuthorInfo.authorName))", "Interface Language & Author (\(IDEAuthorInfo.authorName))"), "globe", {
                showSettingsSheet = true
            }),
            (preferences.tr("Mở Cài đặt, Theme & Font chữ", "Open Themes, Fonts & IDE Settings"), "slider.horizontal.3", {
                showSettingsSheet = true
            })
        ]
        return extensionCommands + base
    }

    @ViewBuilder
    private func missingActiveFileSheetFallback(palette: IDEColorPalette, onDismiss: @escaping () -> Void) -> some View {
        CompatibleNavigationContainer {
            VStack(spacing: 14) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                Text(preferences.tr("Không có tệp nào đang mở.", "No active file open."))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                IDEActionButton(prominence: .prominent, tint: .accentColor, fullWidth: false, compact: true, action: onDismiss) {
                    Text(preferences.tr("Đóng", "Done"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(hex: palette.editorBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Đóng", "Done"), action: onDismiss)
                }
            }
        }
    }
}

private struct HeaderToolsMenuView: View, Equatable {
    let appLanguage: AppLanguage
    let activeLanguageBadge: String
    let enableCodeCompletion: Bool
    let enableLiveDiagnostics: Bool
    let formatOnSave: Bool
    let liveServerRunning: Bool
    let liveServerPort: UInt16
    let isShareLinkEnabled: Bool
    let sharedViewerCount: Int
    let sshConnected: Bool
    let pcSyncConnected: Bool
    let pcSyncTransportLabel: String
    let githubLogin: String
    let isFullScreenZen: Bool
    let foregroundHex: String
    let accentHex: String

    let onCommandPalette: () -> Void
    let onSaveSnapshot: () -> Void
    let onSymbolOutline: () -> Void
    let onTimeline: () -> Void
    let onSetCodeCompletion: (Bool) -> Void
    let onSetLiveDiagnostics: (Bool) -> Void
    let onSetFormatOnSave: (Bool) -> Void
    let onLanguagePicker: () -> Void
    let onFormatDocument: () -> Void
    let onToggleFullScreenZen: () -> Void
    let onOpenSafari: () -> Void
    let onOpenLiveShare: () -> Void
    let onOpenSplitPreview: () -> Void
    let onToggleTerminal: () -> Void
    let onOpenFindBar: () -> Void
    let onOpenPCSync: () -> Void
    let onOpenGitHub: () -> Void
    let onOpenPowerTools: () -> Void
    let onScaffoldStarter: (ProjectStarterKind) -> Void
    let onOpenDaemonManager: () -> Void
    let onOpenTheos: () -> Void
    let onOpenXtool: () -> Void
    let onPickFile: () -> Void
    let onPickFolder: () -> Void
    let onPickZip: () -> Void
    let onExportZip: () -> Void
    let onOpenThemeStudio: () -> Void
    let onSelectLanguage: (AppLanguage) -> Void
    let onOpenSettings: () -> Void
    let tr: (String, String, String?, String?, String?, String?, String?) -> String
    let langDisplayName: (AppLanguage) -> String

    static func == (lhs: HeaderToolsMenuView, rhs: HeaderToolsMenuView) -> Bool {
        lhs.appLanguage == rhs.appLanguage &&
        lhs.activeLanguageBadge == rhs.activeLanguageBadge &&
        lhs.enableCodeCompletion == rhs.enableCodeCompletion &&
        lhs.enableLiveDiagnostics == rhs.enableLiveDiagnostics &&
        lhs.formatOnSave == rhs.formatOnSave &&
        lhs.liveServerRunning == rhs.liveServerRunning &&
        lhs.liveServerPort == rhs.liveServerPort &&
        lhs.isShareLinkEnabled == rhs.isShareLinkEnabled &&
        lhs.sharedViewerCount == rhs.sharedViewerCount &&
        lhs.sshConnected == rhs.sshConnected &&
        lhs.pcSyncConnected == rhs.pcSyncConnected &&
        lhs.pcSyncTransportLabel == rhs.pcSyncTransportLabel &&
        lhs.githubLogin == rhs.githubLogin &&
        lhs.isFullScreenZen == rhs.isFullScreenZen &&
        lhs.foregroundHex == rhs.foregroundHex &&
        lhs.accentHex == rhs.accentHex
    }

    var body: some View {
        Menu {
            Button(action: onCommandPalette) {
                Label(tr("Command Palette & Mở nhanh", "Command Palette & Quick Open", nil, nil, nil, nil, nil), systemImage: "command")
            }

            Button(action: onToggleFullScreenZen) {
                Label(
                    isFullScreenZen
                        ? tr("Thoát Toàn Màn Hình", "Exit Full-Screen Zen", nil, nil, nil, nil, nil)
                        : tr("Toàn Màn Hình (Full-Screen Zen)", "Full-Screen Zen Mode", nil, nil, nil, nil, nil),
                    systemImage: "arrow.up.left.and.arrow.down.right"
                )
            }

            Button(action: onSaveSnapshot) {
                Label(tr("Lưu File & Tạo Mốc Lịch Sử", "Save File & Record Snapshot", nil, nil, nil, nil, nil), systemImage: "externaldrive.badge.checkmark")
            }

            Button(action: onSymbolOutline) {
                Label(tr("Danh sách Hàm / Class (Symbol Outline)", "Symbol Outline (Functions / Classes)", nil, nil, nil, nil, nil), systemImage: "list.bullet.indent")
            }

            Button(action: onTimeline) {
                Label(tr("Lịch sử Phiên bản File (Timeline)", "File Version Timeline", nil, nil, nil, nil, nil), systemImage: "clock.arrow.circlepath")
            }

            Divider()

            Toggle(isOn: Binding(get: { enableCodeCompletion }, set: onSetCodeCompletion)) {
                Label(tr("Gợi ý Code thông minh (Smart IntelliSense)", "Smart Code IntelliSense", nil, nil, nil, nil, nil), systemImage: "text.cursor")
            }

            Toggle(isOn: Binding(get: { enableLiveDiagnostics }, set: onSetLiveDiagnostics)) {
                Label(tr("Báo lỗi trực tiếp trên Editor", "Inline Error Diagnostics", nil, nil, nil, nil, nil), systemImage: "exclamationmark.triangle")
            }

            Toggle(isOn: Binding(get: { formatOnSave }, set: onSetFormatOnSave)) {
                Label(tr("Tự động Format khi Lưu / Chạy", "Auto-Format on Save / Run", nil, nil, nil, nil, nil), systemImage: "arrow.triangle.2.circlepath")
            }

            Button(action: onLanguagePicker) {
                Label(tr("Chọn Ngôn ngữ Code", "Code Language Mode", nil, nil, nil, nil, nil) + " (\(activeLanguageBadge))", systemImage: "chevron.left.forwardslash.chevron.right")
            }

            Button(action: onFormatDocument) {
                Label(tr("Format Document theo Ngôn ngữ", "Format Document by Language", nil, nil, nil, nil, nil), systemImage: "text.alignleft")
            }

            Divider()

            Button(action: onOpenSafari) {
                Label(tr("Mở localhost:\(liveServerPort) trên Safari", "Open localhost:\(liveServerPort) in Safari", nil, nil, nil, nil, nil), systemImage: "safari")
            }

            Button(action: onOpenLiveShare) {
                Label(
                    isShareLinkEnabled
                        ? tr("Chia sẻ Live Preview (BẬT • \(sharedViewerCount))", "Share Live Preview (ON • \(sharedViewerCount))", nil, nil, nil, nil, nil)
                        : tr("Chia sẻ Link Live Preview (:\(liveServerPort))...", "Share Live Preview Link (:\(liveServerPort))...", nil, nil, nil, nil, nil),
                    systemImage: "dot.radiowaves.left.and.right"
                )
            }

            Button(action: onOpenSplitPreview) {
                Label(tr("Xem Split Preview & Web F12", "Open Split Preview & Web F12", nil, nil, nil, nil, nil), systemImage: "rectangle.split.1x2")
            }

            Button(action: onToggleTerminal) {
                Label(
                    sshConnected
                        ? tr("Mở SSH PTY Terminal (SwiftTerm)", "Open SSH PTY Terminal (SwiftTerm)", nil, nil, nil, nil, nil)
                        : tr("Mở Terminal (SwiftTerm)", "Open Terminal (SwiftTerm)", nil, nil, nil, nil, nil),
                    systemImage: "terminal"
                )
            }

            Button(action: onOpenFindBar) {
                Label(tr("Tìm kiếm & Thay thế", "Find & Replace", nil, nil, nil, nil, nil), systemImage: "magnifyingglass")
            }

            Divider()

            Button(action: onOpenPCSync) {
                Label(
                    pcSyncConnected
                        ? tr("Đồng bộ PC <-> Mobile (\(pcSyncTransportLabel))", "PC <-> Mobile Sync (\(pcSyncTransportLabel))", nil, nil, nil, nil, nil)
                        : tr("Đồng bộ 2 chiều PC <-> Mobile (Wi-Fi & 4G/5G)...", "2-Way PC <-> Mobile Sync (Wi-Fi & 4G/5G)...", nil, nil, nil, nil, nil),
                    systemImage: "desktopcomputer"
                )
            }

            Button(action: onOpenGitHub) {
                Label(
                    githubLogin.isEmpty
                        ? tr("GitHub: Đăng nhập & Kho Repo (Private/Public)...", "GitHub: Sign In & Repositories...", nil, nil, nil, nil, nil)
                        : tr("GitHub (@\(githubLogin)) • Kho Repo & PR...", "GitHub (@\(githubLogin)) • Repos & PR...", nil, nil, nil, nil, nil),
                    systemImage: "arrow.triangle.branch"
                )
            }

            Button(action: onOpenPowerTools) {
                Label(tr("Bộ Công Cụ Developer (CP Judge / API / .env / Color)...", "Developer Power Tools (CP Judge / API / .env / Color)...", nil, nil, nil, nil, nil), systemImage: "wrench.and.screwdriver.fill")
            }

            Menu {
                Button { onScaffoldStarter(.modernWebLanding) } label: {
                    Label("Web HTML/CSS/JS Live", systemImage: "globe")
                }
                Button { onScaffoldStarter(.cppCompetitive) } label: {
                    Label("C++20 Competitive", systemImage: "cpu")
                }
                Button { onScaffoldStarter(.pythonAutomation) } label: {
                    Label("Python 3.12 Automation", systemImage: "terminal")
                }
                Button { onScaffoldStarter(.markdownDocs) } label: {
                    Label("Markdown + Mermaid Docs", systemImage: "doc.richtext")
                }
            } label: {
                Label(tr("Tạo Dự Án Mẫu (Starter Templates)", "Starter Templates", nil, nil, nil, nil, nil), systemImage: "rectangle.stack.badge.plus")
            }

            Divider()

            Button(action: onOpenDaemonManager) {
                Label(
                    tr(
                        "Treo Bot & Chạy Ngầm Terminal (24/7 Trên Máy)",
                        "24/7 Background Terminal & Bot Runner (On-Device)",
                        "24/7 本机后台终端与 Bot 运行器",
                        "24/7 端末内バックグラウンド＆Bot",
                        "24/7 기기 내 백그라운드 & 봇 실행",
                        "Локальный 24/7 терминал и боты",
                        "Terminal y Bots 24/7 (Local)"
                    ),
                    systemImage: "waveform.path.ecg"
                )
            }

            Button(action: onOpenTheos) {
                Label(tr("Tạo & Build Theos Tweak / Mod Menu (.deb / .dylib)", "Build Theos Tweak / Mod Menu (.deb / .dylib)", nil, nil, nil, nil, nil), systemImage: "hammer.fill")
            }

            Button(action: onOpenXtool) {
                Label(tr("xtool Studio (Build SwiftUI .ipa & Nhúng .dylib)", "xtool Studio (Build SwiftUI .ipa & Inject .dylib)", nil, nil, nil, nil, nil), systemImage: "cube.transparent.fill")
            }

            Button(action: onPickFile) {
                Label(tr("Mở File lẻ trên máy (File)...", "Open File on Device (File)...", nil, nil, nil, nil, nil), systemImage: "arrow.up.doc")
            }

            Button(action: onPickFolder) {
                Label(tr("Mở Thư mục trên máy (Folder)...", "Open Folder on Device (Folder)...", nil, nil, nil, nil, nil), systemImage: "folder.badge.plus")
            }

            Button(action: onPickZip) {
                Label(tr("Nhập & Tự giải nén File .zip...", "Import & Auto-Extract .zip File...", nil, nil, nil, nil, nil), systemImage: "doc.zipper")
            }

            Button(action: onExportZip) {
                Label(tr("Xuất Dự án ra File .zip", "Export Project Workspace as .zip", nil, nil, nil, nil, nil), systemImage: "square.and.arrow.up")
            }

            Button(action: onOpenThemeStudio) {
                Label(tr("Theme Studio (Tự chỉnh màu Code & App)", "Theme Studio (Customize Code & App Colors)", nil, nil, nil, nil, nil), systemImage: "paintpalette")
            }

            Menu {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        onSelectLanguage(lang)
                    } label: {
                        if appLanguage == lang {
                            Label("\(lang.shortBadge) — \(langDisplayName(lang))", systemImage: "checkmark")
                        } else {
                            Text("\(lang.shortBadge) — \(langDisplayName(lang))")
                        }
                    }
                }
            } label: {
                Label(
                    tr("Ngôn ngữ App", "App Language", "应用语言", "アプリ言語", "앱 언어", "Язык приложения", "Idioma de la app") + " (\(appLanguage.shortBadge))",
                    systemImage: "globe"
                )
            }

            Button(action: onOpenSettings) {
                Label(tr("Theme, Font & Cài đặt", "Themes, Fonts & Settings", nil, nil, nil, nil, nil), systemImage: "slider.horizontal.3")
            }
        } label: {
            Image(systemName: liveServerRunning ? "antenna.radiowaves.left.and.right" : "ellipsis.circle")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(liveServerRunning ? .green : Color(hex: foregroundHex))
                .frame(width: 28, height: 30)
        }
    }
}

/// Tree view opened from an extension's activity-bar button.
struct ActivityTreeTarget: Identifiable {
    let ext: InstalledExtension
    let view: ExtensionWebviewView
    var id: String { ext.id + "/" + view.id }
}

extension MainIDEWorkspaceView {
    /// Two seconds after leaving the screen: what keeps the process running in the background (or not). The freeze on
    /// the way back from PiP / the app switcher came with a process that stopped running within seconds of leaving.
    @MainActor
    func logBackgroundState() {
        let daemon = daemonService
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let app = UIApplication.shared
            guard app.applicationState == .background else { return }
            let remaining = app.backgroundTimeRemaining
            let granted = remaining > 1_000_000 ? "unlimited" : String(format: "%.0f s", remaining)
            let session = AVAudioSession.sharedInstance()
            let audio = session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
                + (session.categoryOptions.contains(.mixWithOthers) ? " mix" : "")
                + (session.isOtherAudioPlaying ? ", other audio playing" : "")
            let pip = AppPiPService.shared.isActive ? "PiP open" : "PiP closed"
            let processes = AlpineRuntimeService.shared.activeProcessCount
            let keepAliveWanted = daemon.isKeepAliveActive
            daemon.keepAliveReport { player in
                AppDiagnosticLog.shared.record("app", "in the background 2 s: background time \(granted); keep-alive "
                    + (keepAliveWanted ? "on" : "off") + ", player \(player); audio \(audio); \(pip); \(processes) process(es)")
            }
        }
    }
}
