import SwiftUI
import UniformTypeIdentifiers

/// Import, enable/disable, uninstall and run VS Code extensions (.vsix).
public struct ExtensionsManagerSheet: View {
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject private var alpine = AlpineRuntimeService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var pendingRemoval: InstalledExtension?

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
                        "Theme và snippet được áp dụng trực tiếp. Mã extension (main) chạy bằng Node.js trong terminal Alpine với API vscode thu gọn: lệnh, thông báo, output, đọc/ghi file workspace. Webview, language server và debugger chưa được hỗ trợ.",
                        "Themes and snippets apply natively. Extension code (main) runs on Node.js inside the Alpine terminal with a reduced vscode API: commands, messages, output, workspace file read/write. Webviews, language servers and debuggers are not supported."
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
            }
            HStack(spacing: 10) {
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
