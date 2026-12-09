import SwiftUI
import UniformTypeIdentifiers

/// Import, enable/disable, uninstall and run VS Code extensions (.vsix).
public struct ExtensionsManagerSheet: View {
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject private var alpine = AlpineRuntimeService.shared
    @ObservedObject private var node = AlpineNodeCompat.shared
    @ObservedObject private var market = ExtensionMarketplaceService.shared
    @ObservedObject private var environment = ExtensionEnvironmentUpdater.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var pendingRemoval: InstalledExtension?
    @State private var knownPanelCount = 0
    @State private var settingsTarget: InstalledExtension?
    @State private var treeTarget: TreeTarget?
    @State private var treeViewsByExt: [String: [ExtensionWebviewView]] = [:]

    private struct TreeTarget: Identifiable {
        let ext: InstalledExtension
        let view: ExtensionWebviewView
        var id: String { ext.id + "/" + view.id }
    }

    private func refreshTreeViews() {
        var map: [String: [ExtensionWebviewView]] = [:]
        for ext in manager.installed where ext.hasMain {
            map[ext.id] = manager.viewContributions(of: ext).treeViews
        }
        treeViewsByExt = map
    }

    public init(manager: ExtensionManagerService, store: ExtensionStoreService, preferences: EditorPreferences, workspace: WorkspaceManager) {
        self.manager = manager
        self.store = store
        self.preferences = preferences
        self.workspace = workspace
    }

    private static var vsixTypes: [UTType] {
        [UTType(filenameExtension: "vsix"), .zip, .data].compactMap { $0 }
    }

    public var body: some View {
        let palette = preferences.activePalette
        CompatibleNavigationContainer {
            List {
                Section {
                    NavigationLink(destination: ExtensionMarketplaceView(manager: manager, store: store, preferences: preferences)) {
                        Label(preferences.tr("Tìm và cài extension (Open VSX)", "Find and install extensions (Open VSX)"), systemImage: "magnifyingglass")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    Button {
                        Task { await market.checkUpdates(manager.installed) }
                    } label: {
                        HStack {
                            Label(market.updates.isEmpty
                                  ? preferences.tr("Kiểm tra cập nhật", "Check for updates")
                                  : preferences.tr("Có \(market.updates.count) bản cập nhật", "\(market.updates.count) updates available"),
                                  systemImage: "arrow.triangle.2.circlepath")
                                .font(.system(size: 13, weight: .semibold))
                            if market.checkingUpdates { ProgressView() }
                        }
                    }
                    .disabled(market.checkingUpdates || manager.installed.isEmpty)
                    Toggle(preferences.tr("Tự động cập nhật extension mỗi ngày", "Update extensions automatically every day"), isOn: $market.autoUpdate)
                        .font(.system(size: 13))
                    if !market.updates.isEmpty {
                        Button {
                            Task {
                                for ext in manager.installed where market.updates[ext.id] != nil {
                                    await market.install(namespace: ext.publisher, name: ext.name, manager: manager, store: store, preferences: preferences)
                                }
                            }
                        } label: {
                            Label(preferences.tr("Cập nhật tất cả", "Update all"), systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .disabled(market.installingID != nil || manager.isBusy)
                    }
                    if !market.message.isEmpty {
                        Text(market.message).font(.system(size: 12)).foregroundColor(Color(hex: palette.gutterForeground))
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label(preferences.tr("Nhập tệp .vsix từ Files", "Import .vsix from Files"), systemImage: "square.and.arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .disabled(manager.isBusy)
                    if manager.isBusy { ProgressView() }
                    if !manager.runningHostIDs.isEmpty {
                        Button {
                            Task { await manager.reloadExtensions(nil) }
                        } label: {
                            Label(preferences.tr("Tải lại extension đang chạy (áp dụng thay đổi)", "Reload running extensions (apply changes)"),
                                  systemImage: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                    if !manager.hostStatus.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.7)
                            Text(manager.hostStatus).font(.system(size: 11.5)).foregroundColor(Color(hex: palette.gutterForeground))
                        }
                    }
                    if !manager.message.isEmpty {
                        Text(manager.message)
                            .font(.system(size: 12))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                    }
                } footer: {
                    Text(preferences.tr(
                        "Theme và snippet được áp dụng trực tiếp. Mã extension (main) chạy bằng Node.js trong máy ảo terminal (DietPi / Debian / Alpine) với API vscode: lệnh, hộp nhập / chọn / thông báo có nút (hiện thành hộp thoại iOS), secret storage và settings được lưu lại, output, đọc/ghi file workspace, webview (thành tab trên thanh tab ngang) và vscode.lm (model của extension được thêm vào Agent). Cài lại .vsix khi extension đang chạy sẽ tự khởi động lại nó, không cần mở lại app. Language server và debugger chưa được hỗ trợ.",
                        "Themes and snippets apply natively. Extension code (main) runs on Node.js inside the terminal VM (DietPi / Debian / Alpine) with the vscode API: commands, input / quick pick / message buttons (shown as iOS dialogs), persistent secret storage and settings, output, workspace file read/write, webviews (tabs in the horizontal tab bar) and vscode.lm (an extension's models are added to the Agent). Re-installing a .vsix while it runs restarts it — no app restart needed. Language servers and debuggers are not supported."
                    ))
                }

                Section {
                    HStack(spacing: 8) {
                        if node.isWorking {
                            ProgressView()
                        } else {
                            Image(systemName: node.isReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(node.isReady ? .green : .orange)
                        }
                        Text(node.summary.isEmpty
                             ? preferences.tr("Node.js chưa được kiểm tra", "Node.js has not been checked yet")
                             : node.summary)
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(hex: palette.foreground))
                    }
                    Button {
                        Task { _ = await node.ensureNode(force: true, userInitiated: true) }
                    } label: {
                        Label(node.isReady
                              ? preferences.tr("Kiểm tra lại Node.js", "Re-check Node.js")
                              : (alpine.usesVM
                                 ? preferences.tr("Cài Node.js trong máy ảo", "Install Node.js in the VM")
                                 : preferences.tr("Cài / sửa Node.js cho iSH", "Install / repair Node.js for iSH")),
                              systemImage: "wrench.and.screwdriver")
                    }
                    .disabled(node.isWorking || !alpine.isAvailable)
                } header: {
                    Text(alpine.usesVM ? preferences.tr("Node.js trong máy ảo", "Node.js in the VM") : preferences.tr("Node.js trong Alpine", "Node.js in Alpine"))
                } footer: {
                    Text(alpine.usesVM
                         ? preferences.tr(
                            "Extension host chạy bằng Node.js của bản Linux trong máy ảo terminal (Alpine: apk, Debian / DietPi: Node.js 22 chính thức), trên CPU arm64 thật được giả lập đầy đủ, nên extension cần Node mới (và gói native linux-arm64 / alpine-arm64) chạy như trên PC.",
                            "The extension host runs on the VM Linux's Node.js (Alpine: apk, Debian / DietPi: official Node.js 22) inside the terminal VM, a fully emulated arm64 CPU, so extensions that need a recent Node (and native linux-arm64 / alpine-arm64 packages) run as on a PC.")
                         : preferences.tr(
                            "Node 20.15 của Alpine 3.19 bị lỗi “Illegal instruction” (mã 132) trên trình giả lập iSH nên extension không chạy được. Cityiscoding tự cài bản Node 20.8.1 + ICU 73 từ kho Alpine 3.18 (cần Wi-Fi, ~40 MB) rồi chạy extension host bằng bản đó.",
                            "Node 20.15 from Alpine 3.19 crashes with “Illegal instruction” (code 132) on the iSH emulator, so extensions could not start. Cityiscoding installs Node 20.8.1 + ICU 73 from the Alpine 3.18 repositories (needs Wi-Fi, ~40 MB) and runs the extension host with it."))
                }

                Section {
                    HStack(spacing: 8) {
                        if environment.checking { ProgressView() } else {
                            Image(systemName: "shippingbox.fill").foregroundColor(.accentColor)
                        }
                        Text(environment.cursorVersion.isEmpty
                             ? preferences.tr("API VS Code \(environment.version)", "VS Code API \(environment.version)")
                             : preferences.tr("API VS Code \(environment.version) · Cursor \(environment.cursorVersion)", "VS Code API \(environment.version) · Cursor \(environment.cursorVersion)"))
                            .font(.system(size: 12.5))
                    }
                    if let checked = environment.lastChecked {
                        Text(preferences.tr("Kiểm tra lần cuối: ", "Last checked: ") + checked.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    Button {
                        Task {
                            if await environment.refresh() { await manager.reloadExtensions(nil) }
                        }
                    } label: {
                        Label(preferences.tr("Cập nhật môi trường extension ngay", "Update the extension environment now"), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(environment.checking)
                    if !environment.message.isEmpty {
                        Text(environment.message).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                } header: {
                    Text(preferences.tr("Môi trường extension", "Extension environment"))
                } footer: {
                    Text(preferences.tr(
                        "Extension host báo API VS Code ổn định mới nhất và phiên bản Cursor Linux arm64 mới nhất (tự kiểm tra mỗi ngày). Patch mode (sửa workbench.desktop.main.js) được chấp nhận: host gieo urlService.registerHandler, bật cờ patch mode trong storage của chính extension và trong user-data của Cursor, extension ghi được file, rồi app chỉ tải lại extension host — không cần mở lại app.",
                        "The extension host reports the latest stable VS Code API and the latest Cursor Linux arm64 product version (checked daily). Patch mode is accepted: the host seeds urlService.registerHandler, turns on the patch-mode flag in the extension's own storage and in the Cursor user-data, the extension can write workbench files, and the app only restarts the extension host — no app restart needed."))
                }

                if !manager.modelProviders.isEmpty || manager.installed.contains(where: { !($0.modelVendors ?? []).isEmpty }) {
                    modelSection(palette: palette)
                }

                Section(preferences.tr("Đã cài (\(manager.installed.count))", "Installed (\(manager.installed.count))")) {
                    if manager.installed.isEmpty {
                        Text(preferences.tr("Chưa có extension nào. Bấm “Tìm và cài extension” hoặc nhập tệp .vsix.", "Nothing installed yet. Use “Find and install extensions” or import a .vsix."))
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    ForEach(manager.installed) { ext in
                        extensionRow(ext, palette: palette)
                    }
                }

                if !manager.hostLog.isEmpty {
                    Section {
                        ForEach(Array(manager.hostLog.suffix(60).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Color(hex: palette.foreground))
                        }
                        Button(preferences.tr("Xóa log", "Clear log")) { manager.clearLog() }
                    } header: {
                        Text(preferences.tr("Log extension host", "Extension host log"))
                    }
                }
            }
            .navigationTitle(preferences.tr("Extensions", "Extensions"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
            .onAppear {
                knownPanelCount = manager.webviewPanels.count
                refreshTreeViews()
            }
            .onChange(of: manager.installed) { _ in refreshTreeViews() }
            // An extension opened a webview tab: close this sheet so the new tab is visible.
            .onChange(of: manager.webviewPanels.count) { count in
                if count > knownPanelCount { dismiss() }
                knownPanelCount = count
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.vsixTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task {
                for url in urls {
                    await manager.installVSIX(from: url, store: store, preferences: preferences)
                }
            }
        }
        .sheet(item: $settingsTarget) { ext in
            ExtensionSettingsSheet(ext: ext, preferences: preferences)
        }
        .background(
            EmptyView().sheet(item: $treeTarget) { target in
                ExtensionTreeViewSheet(ext: target.ext, view: target.view, manager: manager, preferences: preferences)
            }
        )
        .onChange(of: manager.settingsRequestID) { id in
            guard let id, let ext = manager.installed.first(where: { $0.id == id }) else { return }
            manager.settingsRequestID = nil
            settingsTarget = ext
        }
        .alert(item: $pendingRemoval) { ext in
            Alert(
                title: Text(preferences.tr("Gỡ \(ext.displayName)?", "Uninstall \(ext.displayName)?")),
                message: Text(preferences.tr("Theme, snippet và tệp extension sẽ bị xóa.", "Its themes, snippets and files will be removed.")),
                primaryButton: .destructive(Text(preferences.tr("Gỡ", "Uninstall"))) {
                    manager.uninstall(id: ext.id, store: store, preferences: preferences)
                },
                secondaryButton: .cancel()
            )
        }
    }

    @ViewBuilder
    private func extensionRow(_ ext: InstalledExtension, palette: IDEColorPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ext.displayName).font(.system(size: 14, weight: .bold))
                    Text("\(ext.publisher) · v\(ext.version)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    if let newer = market.updates[ext.id] {
                        Button {
                            Task { await market.install(namespace: ext.publisher, name: ext.name, manager: manager, store: store, preferences: preferences) }
                        } label: {
                            Label(preferences.tr("Cập nhật lên v\(newer)", "Update to v\(newer)"), systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .disabled(market.installingID != nil || manager.isBusy)
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { ext.enabled },
                    set: { manager.setEnabled($0, id: ext.id, store: store, preferences: preferences) }
                ))
                .labelsHidden()
            }
            if !ext.description.isEmpty {
                Text(ext.description).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(3)
            }
            ForEach(manager.statusItems.filter { $0.extensionID == ext.id }) { item in
                Button {
                    manager.statusItemClicked(item)
                } label: {
                    Label(item.plainText.isEmpty ? item.name : item.plainText, systemImage: "rectangle.bottomthird.inset.filled")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .disabled(!item.hasCommand)
            }
            HStack(spacing: 6) {
                chip("\(ext.themeIDs.count) theme", icon: "paintpalette", show: ext.themeIDs.count > 0)
                chip("\(ext.snippetIDs.count) snippet", icon: "text.badge.plus", show: ext.snippetIDs.count > 0)
                chip("\(ext.commands.count) lệnh", icon: "command", show: ext.commands.count > 0)
                chip("\(ext.languageCount) ngôn ngữ", icon: "chevron.left.forwardslash.chevron.right", show: ext.languageCount > 0)
                chip("Node host", icon: "shippingbox", show: ext.hasMain)
                chip("\(ext.webviewViews?.count ?? 0) webview", icon: "macwindow", show: (ext.webviewViews?.count ?? 0) > 0)
                chip("Model → Agent", icon: "brain", show: !(ext.modelVendors ?? []).isEmpty)
            }
            HStack(spacing: 10) {
                if ext.hasMain {
                    if manager.isHostRunning(ext.id) {
                        Button {
                            manager.stopHost(extensionID: ext.id)
                        } label: {
                            Label(preferences.tr("Dừng", "Stop"), systemImage: "stop.circle")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Button {
                            let file = workspace.activeTab?.fileURL
                            Task { await manager.activate(ext, activeFile: file, workspaceRoot: workspace.rootURL) }
                        } label: {
                            Label(preferences.tr("Kích hoạt", "Activate"), systemImage: "bolt")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .disabled(!ext.enabled || !alpine.isAvailable || manager.runningCommandID != nil)
                    }
                }
                if ext.hasMain, !(ext.webviewViews ?? []).isEmpty || !(treeViewsByExt[ext.id] ?? []).isEmpty {
                    Menu {
                        ForEach(ext.webviewViews ?? []) { view in
                            Button(view.name) {
                                let file = workspace.activeTab?.fileURL
                                Task { await manager.openView(view, of: ext, activeFile: file, workspaceRoot: workspace.rootURL) }
                            }
                        }
                        ForEach(treeViewsByExt[ext.id] ?? []) { view in
                            Button {
                                treeTarget = TreeTarget(ext: ext, view: view)
                            } label: {
                                Label(view.name, systemImage: "list.bullet.indent")
                            }
                        }
                    } label: {
                        Label(preferences.tr("Mở giao diện", "Open view"), systemImage: "macwindow")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .disabled(!ext.enabled || !alpine.isAvailable || manager.runningCommandID != nil)
                }
                if ext.hasMain && !ext.commands.isEmpty {
                    Menu {
                        ForEach(ext.commands) { command in
                            Button(command.title) {
                                let file = workspace.activeTab?.fileURL
                                Task { await manager.runCommand(command, of: ext, activeFile: file, workspaceRoot: workspace.rootURL) }
                            }
                        }
                    } label: {
                        Label(manager.runningCommandID == nil ? preferences.tr("Chạy lệnh", "Run command") : preferences.tr("Đang chạy…", "Running…"), systemImage: "play.circle")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .disabled(!ext.enabled || !alpine.isAvailable || manager.runningCommandID != nil)
                }
                Spacer()
                if ext.hasMain {
                    Button {
                        settingsTarget = ext
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                }
                Button(role: .destructive) {
                    pendingRemoval = ext
                } label: {
                    Label(preferences.tr("Gỡ", "Uninstall"), systemImage: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
            }
            if ext.hasMain {
                let events = ext.activationEvents ?? []
                Text(events.isEmpty
                     ? preferences.tr("Kích hoạt khi dùng lệnh / view của extension (như VS Code).", "Activates when one of its commands / views is used (like VS Code).")
                     : preferences.tr("Kích hoạt theo khai báo của extension: ", "Activates as the extension declares: ") + events.prefix(6).joined(separator: ", ")
                        + (events.count > 6 ? " …" : ""))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func modelSection(palette: IDEColorPalette) -> some View {
        Section {
            ForEach(manager.installed.filter { !($0.modelVendors ?? []).isEmpty }) { ext in
                ForEach(ext.modelVendors ?? [], id: \.self) { vendor in
                    let provider = manager.modelProviders.first { $0.extensionID == ext.id && $0.vendor == vendor }
                    let accounts = manager.authAccounts.filter { $0.extensionID == ext.id }
                    let currentAccount = accounts.first(where: { $0.preferred }) ?? accounts.first
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "brain").foregroundColor(Color(hex: palette.accent))
                            Text("\(ext.displayName) · \(vendor)").font(.system(size: 13, weight: .semibold))
                            Spacer()
                            if let provider {
                                Text(verbatim: "\(provider.models.count) model").font(.system(size: 11)).foregroundColor(.secondary)
                            }
                        }
                        if let current = currentAccount {
                            Text(preferences.tr("Tài khoản: ", "Account: ") + current.label)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                        if let error = provider?.error {
                            Text(error).font(.system(size: 11)).foregroundColor(.orange)
                        } else if let provider, !provider.models.isEmpty {
                            Text(provider.models.prefix(6).map { $0.displayName }.joined(separator: ", "))
                                .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
                        }
                        HStack(spacing: 12) {
                            Button {
                                Task { await manager.manageModels(extensionID: ext.id, vendor: vendor) }
                            } label: {
                                Label(preferences.tr("Quản lý model / API key", "Manage models / API key"), systemImage: "key")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!ext.enabled || !alpine.isAvailable)
                            Button {
                                Task { _ = try? await manager.extensionModels(baseURL: ExtensionManagerService.modelBaseURL(extensionID: ext.id, vendor: vendor)) }
                            } label: {
                                Label(preferences.tr("Tải danh sách model", "Load models"), systemImage: "arrow.down.circle")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.borderless)
                            .disabled(!ext.enabled || !alpine.isAvailable)
                            if let accountProvider = accounts.first?.provider {
                                Button {
                                    manager.switchExtensionAccount(extensionID: ext.id, provider: accountProvider)
                                } label: {
                                    Label(preferences.tr("Đổi tài khoản", "Switch account"), systemImage: "person.crop.circle.badge.plus")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .buttonStyle(.borderless)
                                .disabled(!ext.enabled || !alpine.isAvailable || !manager.isHostRunning(ext.id))
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(preferences.tr("Model từ extension cho Agent", "Models from extensions for the Agent"))
        } footer: {
            Text(preferences.tr(
                "Extension đăng ký model qua vscode.lm (VS Code 1.104+). Khi có model, Cityiscoding tạo một nhà cung cấp tương ứng trong Cài đặt Agent; khi chat, app tự khởi động extension trong Alpine và chuyển câu hỏi cho nó. Nhập API key bằng nút “Quản lý”. “Đổi tài khoản” gọi forceNewSession của vscode.authentication (chọn email hiện có hoặc thêm tài khoản). Danh sách model được làm mới có debounce để tránh đơ UI.",
                "Extensions register models through vscode.lm (VS Code 1.104+). Once models exist, Cityiscoding adds a matching provider in the Agent settings; when you chat, the app starts the extension in Alpine and forwards the request. Enter the API key with “Manage”. “Switch account” calls vscode.authentication forceNewSession (pick an existing email or add another). Model lists refresh with debounce so the UI does not freeze."
            ))
        }
    }

    @ViewBuilder
    private func chip(_ text: String, icon: String, show: Bool) -> some View {
        if show {
            Label(text, systemImage: icon)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.15))
                .cornerRadius(5)
        }
    }
}
