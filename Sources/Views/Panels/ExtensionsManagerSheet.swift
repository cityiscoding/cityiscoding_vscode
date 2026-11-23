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
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var pendingRemoval: InstalledExtension?
    @State private var knownPanelCount = 0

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
                    Button {
                        showImporter = true
                    } label: {
                        Label(preferences.tr("Nhập tệp .vsix từ Files", "Import .vsix from Files"), systemImage: "square.and.arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .disabled(manager.isBusy)
                    if manager.isBusy { ProgressView() }
                    if !manager.message.isEmpty {
                        Text(manager.message)
                            .font(.system(size: 12))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                    }
                } footer: {
                    Text(preferences.tr(
                        "Theme và snippet được áp dụng trực tiếp. Mã extension (main) chạy bằng Node.js trong terminal Alpine với API vscode thu gọn: lệnh, thông báo, output, đọc/ghi file workspace và webview. Khi extension mở một webview (như trên VS Code), giao diện của nó hiện thành một tab trên thanh tab ngang. Language server và debugger chưa được hỗ trợ.",
                        "Themes and snippets apply natively. Extension code (main) runs on Node.js inside the Alpine terminal with a reduced vscode API: commands, messages, output, workspace file read/write and webviews. When an extension opens a webview (as in VS Code) its UI appears as a tab in the horizontal tab bar. Language servers and debuggers are not supported."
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
                              : preferences.tr("Cài / sửa Node.js cho iSH", "Install / repair Node.js for iSH"),
                              systemImage: "wrench.and.screwdriver")
                    }
                    .disabled(node.isWorking || !alpine.isAvailable)
                } header: {
                    Text(preferences.tr("Node.js trong Alpine", "Node.js in Alpine"))
                } footer: {
                    Text(preferences.tr(
                        "Node 20.15 của Alpine 3.19 bị lỗi “Illegal instruction” (mã 132) trên trình giả lập iSH nên extension không chạy được. 3012 tự cài bản Node 20.8.1 + ICU 73 từ kho Alpine 3.18 (cần Wi-Fi, ~40 MB) rồi chạy extension host bằng bản đó.",
                        "Node 20.15 from Alpine 3.19 crashes with “Illegal instruction” (code 132) on the iSH emulator, so extensions could not start. 3012 installs Node 20.8.1 + ICU 73 from the Alpine 3.18 repositories (needs Wi-Fi, ~40 MB) and runs the extension host with it."
                    ))
                }

                Section(preferences.tr("Đã cài (\(manager.installed.count))", "Installed (\(manager.installed.count))")) {
                    if manager.installed.isEmpty {
                        Text(preferences.tr("Chưa có extension nào. Nhập tệp .vsix hoặc cài từ Open VSX ở thanh bên.", "Nothing installed yet. Import a .vsix or install from Open VSX in the sidebar."))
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
            .onAppear { knownPanelCount = manager.webviewPanels.count }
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
            HStack(spacing: 6) {
                chip("\(ext.themeIDs.count) theme", icon: "paintpalette", show: ext.themeIDs.count > 0)
                chip("\(ext.snippetIDs.count) snippet", icon: "text.badge.plus", show: ext.snippetIDs.count > 0)
                chip("\(ext.commands.count) lệnh", icon: "command", show: ext.commands.count > 0)
                chip("\(ext.languageCount) ngôn ngữ", icon: "chevron.left.forwardslash.chevron.right", show: ext.languageCount > 0)
                chip("Node host", icon: "shippingbox", show: ext.hasMain)
                chip("\(ext.webviewViews?.count ?? 0) webview", icon: "macwindow", show: (ext.webviewViews?.count ?? 0) > 0)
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
                if ext.hasMain, let views = ext.webviewViews, !views.isEmpty {
                    Menu {
                        ForEach(views) { view in
                            Button(view.name) {
                                let file = workspace.activeTab?.fileURL
                                Task { await manager.openView(view, of: ext, activeFile: file, workspaceRoot: workspace.rootURL) }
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
                Button(role: .destructive) {
                    pendingRemoval = ext
                } label: {
                    Label(preferences.tr("Gỡ", "Uninstall"), systemImage: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
            }
            if ext.hasMain {
                Toggle(isOn: Binding(
                    get: { manager.isAutostart(ext.id) },
                    set: { manager.setAutostart($0, id: ext.id) }
                )) {
                    Text(preferences.tr("Tự kích hoạt khi mở app", "Activate when the app starts"))
                        .font(.system(size: 12))
                }
                if ext.activatesOnStartup {
                    Text(preferences.tr(
                        "Trên VS Code extension này tự chạy ngay khi khởi động. Bật công tắc trên để làm tương tự (khởi động Node trong Alpine nên có thể tốn pin).",
                        "VS Code activates this extension at startup. Turn the switch on to do the same (it starts Node in Alpine, which can cost battery)."
                    ))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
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
