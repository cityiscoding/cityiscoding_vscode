import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The project's files as one flat lazy list: smooth with big trees, remembers what was open and where it was
/// scrolled, and offers every file operation on long press (plus drag and drop to move).
struct FileTreeView: View {
    @ObservedObject var workspace: WorkspaceManager
    let palette: IDEColorPalette
    let onSelectFile: (URL) -> Void
    let onExtractZip: (URL) -> Void
    let onNewFile: (URL) -> Void
    let onNewFolder: (URL) -> Void
    let onRename: (URL) -> Void
    let onOpenTerminal: (URL) -> Void

    @ObservedObject private var store = ExplorerStateStore.shared
    @State private var clipboard: (url: URL, cut: Bool)?
    @State private var deleting: Row?
    @State private var moving: Row?
    @State private var visible: Set<String> = []
    @State private var dropTarget: String?
    @State private var restored = false

    struct Row: Identifiable {
        let node: FileNode
        let depth: Int
        let path: String
        var id: String { node.id }
    }

    private var rows: [Row] {
        var result: [Row] = []
        func add(_ nodes: [FileNode], depth: Int, prefix: String) {
            for node in nodes {
                let path = prefix.isEmpty ? node.name : prefix + "/" + node.name
                result.append(Row(node: node, depth: depth, path: path))
                if node.isDirectory, store.state.expanded.contains(path), let children = node.children {
                    add(children, depth: depth + 1, prefix: path)
                }
            }
        }
        add(workspace.fileTree, depth: 0, prefix: "")
        return result
    }

    var body: some View {
        let rows = self.rows
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { row in
                        line(row)
                            .id(row.path)
                            .onAppear {
                                visible.insert(row.path)
                                loadIfNeeded(row)
                            }
                            .onDisappear { visible.remove(row.path) }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 40)
            }
            .onAppear {
                store.open(project: workspace.rootURL.lastPathComponent)
                restore(proxy)
            }
            .onChange(of: workspace.rootURL) { root in
                store.open(project: root.lastPathComponent)
                restored = false
            }
            .onChange(of: workspace.fileTree.count) { _ in restore(proxy) }
            .onDisappear {
                guard restored else { return }
                let order = self.rows.map(\.path)
                store.rememberTop(order.first { visible.contains($0) })
            }
        }
        .confirmationDialog("Xoá “\(deleting?.node.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Xoá", role: .destructive) {
                if let row = deleting {
                    workspace.deleteItem(at: row.node.url)
                    store.removed(row.path)
                }
                deleting = nil
            }
            Button("Huỷ", role: .cancel) { deleting = nil }
        } message: {
            Text("Có thể khôi phục từ danh sách file vừa xoá trong cây tệp.")
        }
        .sheet(item: $moving) { row in
            FolderPickerSheet(item: row.path, name: row.node.name, folders: folders()) { folder in
                move(row.node.url, from: row.path, to: folder)
            }
        }
    }

    private func restore(_ proxy: ScrollViewProxy) {
        guard !restored, !workspace.fileTree.isEmpty else { return }
        let top = store.savedTop
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            if let top { proxy.scrollTo(top, anchor: .top) }
            restored = true
        }
    }

    /// A remembered open folder that is scanned lazily loads when its row appears.
    private func loadIfNeeded(_ row: Row) {
        if row.node.isDirectory, row.node.isLazy, store.state.expanded.contains(row.path) {
            workspace.loadLazyChildren(of: row.node)
        }
    }

    private func status(_ node: FileNode) -> WorkspaceFileDiffStatus {
        node.isDirectory ? workspace.folderDiffStatus(for: node) : workspace.diffStatus(for: node.url, isDeletedGhost: node.isDeletedGhost)
    }

    private func line(_ row: Row) -> some View {
        let node = row.node
        let state = status(node)
        let tint = state.colorHex(isDark: palette.isDark).map { Color(hex: $0) }
        let open = store.state.expanded.contains(row.path)
        let active = workspace.activeTabID == node.url
        return Button {
            tap(row)
        } label: {
            HStack(spacing: 6) {
                if node.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .frame(width: 12)
                    Image(systemName: open ? "folder.fill" : "folder")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(hex: palette.accent))
                } else {
                    Spacer().frame(width: 12)
                    FileLanguageIconView(language: node.language, fileName: node.name, size: 13)
                        .opacity(node.isDeletedGhost ? 0.55 : 1)
                }
                Text(node.name)
                    .font(.system(size: 13, weight: active ? .semibold : .regular))
                    .foregroundColor(tint ?? Color(hex: palette.foreground))
                    .strikethrough(state.isStrikethrough, color: tint ?? Color(hex: palette.foreground))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if clipboard?.cut == true && clipboard?.url == node.url {
                    Image(systemName: "scissors").font(.system(size: 10)).foregroundColor(.orange)
                }
                if node.isDirectory {
                    if open && node.isLazy { ProgressView().scaleEffect(0.55) }
                    if let tint { Circle().fill(tint).frame(width: 6, height: 6) }
                } else if let badge = state.badgeText {
                    if node.isDeletedGhost {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 9.5, weight: .bold)).foregroundColor(tint)
                    }
                    Text(badge)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(tint)
                }
            }
            .padding(.leading, CGFloat(row.depth) * 14)
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(dropTarget == row.path ? Color(hex: palette.accent).opacity(0.25)
                          : (active ? Color(hex: palette.currentLineBackground) : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .contextMenu { menu(row) }
        .onDrag {
            // Dragging moves within this tree; the path never leaves the app.
            NSItemProvider(object: row.path as NSString)
        }
        .onDrop(of: [.text], isTargeted: Binding(get: { dropTarget == row.path }, set: { dropTarget = $0 && node.isDirectory ? row.path : nil })) { providers in
            guard node.isDirectory, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: NSString.self) { value, _ in
                guard let source = value as? String else { return }
                Task { @MainActor in
                    move(workspace.rootURL.appendingPathComponent(source), from: source, to: row.path)
                }
            }
            return true
        }
    }

    private func tap(_ row: Row) {
        let node = row.node
        if node.isDirectory {
            let open = !store.state.expanded.contains(row.path)
            withAnimation(.easeOut(duration: 0.16)) { store.setExpanded(row.path, open) }
            if open && node.isLazy { workspace.loadLazyChildren(of: node) }
        } else if node.isDeletedGhost {
            workspace.restoreDeletedFile(at: node.url)
        } else {
            onSelectFile(node.url)
        }
    }

    @ViewBuilder
    private func menu(_ row: Row) -> some View {
        let node = row.node
        let folder = node.isDirectory ? node.url : node.url.deletingLastPathComponent()
        let folderPath = node.isDirectory ? row.path : (row.path as NSString).deletingLastPathComponent
        if node.isDeletedGhost {
            Button { workspace.restoreDeletedFile(at: node.url) } label: { Label("Khôi phục file", systemImage: "arrow.uturn.backward") }
            Button { workspace.dismissDeletedGhost(at: node.url) } label: { Label("Ẩn khỏi danh sách", systemImage: "eye.slash") }
        } else {
            if !node.isDirectory {
                Button { onSelectFile(node.url) } label: { Label("Mở / sửa", systemImage: "pencil.and.outline") }
                if node.url.pathExtension.lowercased() == "zip" {
                    Button { onExtractZip(node.url) } label: { Label("Giải nén tại đây", systemImage: "archivebox") }
                }
            }
            Section {
                Button { store.setExpanded(folderPath, true); onNewFile(folder) } label: { Label("File mới", systemImage: "doc.badge.plus") }
                Button { store.setExpanded(folderPath, true); onNewFolder(folder) } label: { Label("Thư mục mới", systemImage: "folder.badge.plus") }
            }
            Section {
                Button { onRename(node.url) } label: { Label("Đổi tên", systemImage: "pencil") }
                Button { moving = row } label: { Label("Di chuyển tới…", systemImage: "folder.badge.gearshape") }
                Button { duplicate(node.url) } label: { Label("Nhân bản", systemImage: "plus.square.on.square") }
                Button { clipboard = (node.url, false) } label: { Label("Sao chép", systemImage: "doc.on.doc") }
                Button { clipboard = (node.url, true) } label: { Label("Cắt", systemImage: "scissors") }
                if let clipboard {
                    Button { paste(clipboard, into: folder, path: folderPath) } label: {
                        Label("Dán “\(clipboard.url.lastPathComponent)” vào đây", systemImage: "doc.on.clipboard")
                    }
                }
            }
            Section {
                Button { UIPasteboard.general.string = row.path } label: { Label("Chép đường dẫn", systemImage: "link") }
                if !node.isDirectory {
                    Button { NativeDocumentPickerPresenter.shared.presentShareSheet(for: node.url) } label: {
                        Label("Chia sẻ", systemImage: "square.and.arrow.up")
                    }
                }
                Button { onOpenTerminal(folder) } label: { Label("Mở terminal tại đây", systemImage: "terminal") }
            }
            Button(role: .destructive) { deleting = row } label: { Label("Xoá", systemImage: "trash") }
        }
    }

    // MARK: - Operations

    private func folders() -> [String] {
        var result = [""]
        func add(_ nodes: [FileNode], prefix: String, depth: Int) {
            for node in nodes where node.isDirectory && !node.isDeletedGhost && result.count < 600 {
                let path = prefix.isEmpty ? node.name : prefix + "/" + node.name
                if [".git", "node_modules"].contains(node.name) { continue }
                result.append(path)
                if depth < 6, let children = node.children { add(children, prefix: path, depth: depth + 1) }
            }
        }
        add(workspace.fileTree, prefix: "", depth: 0)
        return result
    }

    private func move(_ url: URL, from path: String, to folder: String) {
        guard ExplorerState.canMove(path, into: folder) else { return }
        let directory = folder.isEmpty ? workspace.rootURL : workspace.rootURL.appendingPathComponent(folder, isDirectory: true)
        let name = ExplorerState.copyName(url.lastPathComponent) { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        guard workspace.relocateItem(at: url, to: directory.appendingPathComponent(name)) else { return }
        store.moved(from: path, to: folder.isEmpty ? name : folder + "/" + name)
        store.setExpanded(folder, true)
    }

    private func duplicate(_ url: URL) {
        workspace.copyItem(at: url, into: url.deletingLastPathComponent())
    }

    private func paste(_ item: (url: URL, cut: Bool), into folder: URL, path: String) {
        if item.cut {
            move(item.url, from: workspace.relativePath(for: item.url), to: path)
            clipboard = nil
        } else {
            workspace.copyItem(at: item.url, into: folder)
        }
        store.setExpanded(path, true)
    }
}

/// Where to move a file or folder.
private struct FolderPickerSheet: View {
    let item: String
    let name: String
    let folders: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationContainer {
            List {
                ForEach(folders.filter { ExplorerState.canMove(item, into: $0) }, id: \.self) { folder in
                    Button {
                        onPick(folder)
                        dismiss()
                    } label: {
                        Label(folder.isEmpty ? "(gốc dự án)" : folder, systemImage: "folder")
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                }
            }
            .navigationTitle("Chuyển “\(name)” tới")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Huỷ") { dismiss() } }
            }
        }
    }
}
