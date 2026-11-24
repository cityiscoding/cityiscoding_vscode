import SwiftUI
import UIKit

/// A VS Code tree view contributed by an extension (`contributes.views` + `registerTreeDataProvider` /
/// `createTreeView`), shown natively: lazy children, item commands, the item context menu (`view/item/context`),
/// title actions (`view/title`), the view message, welcome content and the extension's status bar items.
struct ExtensionTreeViewSheet: View {
    let ext: InstalledExtension
    let view: ExtensionWebviewView
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var preferences: EditorPreferences
    @Environment(\.dismiss) private var dismiss

    @State private var roots: [ExtensionTreeNode] = []
    @State private var children: [String: [ExtensionTreeNode]] = [:]
    @State private var expanded: Set<String> = []
    @State private var loadingHandles: Set<String> = []
    @State private var loading = false
    @State private var error = ""
    @State private var contributions = ExtensionViewContributions()

    private var key: String { ExtensionManagerService.treeKey(ext.id, view.id) }
    private var meta: ExtensionTreeMeta? { manager.treeMeta[key] }

    var body: some View {
        CompatibleNavigationContainer {
            List {
                let statusItems = manager.statusItems.filter { $0.extensionID == ext.id }
                if !statusItems.isEmpty {
                    Section {
                        ForEach(statusItems) { item in
                            Button {
                                manager.statusItemClicked(item)
                            } label: {
                                Label(item.plainText.isEmpty ? item.name : item.plainText, systemImage: "info.circle")
                                    .font(.system(size: 13))
                            }
                            .disabled(!item.hasCommand)
                        }
                    }
                }
                if let message = meta?.message, !message.isEmpty {
                    Section { Text(message).font(.system(size: 13)).foregroundColor(.secondary) }
                }
                Section {
                    if loading && roots.isEmpty {
                        HStack { ProgressView(); Text(preferences.tr("Đang tải…", "Loading…")).foregroundColor(.secondary) }
                    }
                    if !error.isEmpty {
                        Text(error).font(.system(size: 12)).foregroundColor(.orange)
                    }
                    if !loading && roots.isEmpty && error.isEmpty {
                        if let welcome = contributions.welcome[view.id] {
                            Text(ExtensionMarketplaceDetailView.markdown(welcome)).font(.system(size: 13))
                        } else {
                            Text(preferences.tr("View này đang trống.", "This view is empty.")).foregroundColor(.secondary)
                        }
                    }
                    ForEach(flattened(), id: \.node.handle) { row in
                        nodeRow(row.node, depth: row.depth)
                    }
                }
            }
            .navigationTitle(meta?.title.isEmpty == false ? meta!.title : view.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(preferences.tr("Đóng", "Close")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    titleMenu
                }
            }
            .refreshable { await reload() }
        }
        .task {
            contributions = manager.viewContributions(of: ext)
            await reload()
            manager.setTreeOpen(true, ext: ext, view: view.id)
        }
        .onDisappear { manager.setTreeOpen(false, ext: ext, view: view.id) }
        .onChange(of: manager.treeVersions[key] ?? 0) { _ in
            Task { await reload() }
        }
    }

    // MARK: Rows

    private struct Row {
        let node: ExtensionTreeNode
        let depth: Int
    }

    /// Visible rows in order (expanded nodes followed by their loaded children).
    private func flattened() -> [Row] {
        var rows: [Row] = []
        func walk(_ nodes: [ExtensionTreeNode], depth: Int) {
            for node in nodes {
                rows.append(Row(node: node, depth: depth))
                if expanded.contains(node.handle), let kids = children[node.handle] {
                    walk(kids, depth: depth + 1)
                }
            }
        }
        walk(roots, depth: 0)
        return rows
    }

    private func itemMenus(for node: ExtensionTreeNode) -> [ExtensionMenuCommand] {
        let context = manager.whenContext(extensionID: ext.id, view: view.id, item: node)
        return contributions.itemMenus.filter { ExtensionWhen.matches($0.when, context: context) }
    }

    @ViewBuilder
    private func nodeRow(_ node: ExtensionTreeNode, depth: Int) -> some View {
        let menus = itemMenus(for: node)
        HStack(spacing: 6) {
            if node.state != 0 {
                Image(systemName: expanded.contains(node.handle) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 14)
            } else {
                Color.clear.frame(width: 14)
            }
            if node.checkbox >= 0 {
                Button {
                    manager.treeCheckbox(node, checked: node.checkbox == 0, ext: ext, view: view.id)
                } label: {
                    Image(systemName: node.checkbox == 1 ? "checkmark.square.fill" : "square")
                }
                .buttonStyle(.borderless)
            }
            if let symbol = Self.symbol(for: node.icon) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundColor(.accentColor).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(node.label).font(.system(size: 14)).lineLimit(2)
                if !node.description.isEmpty {
                    Text(node.description).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if loadingHandles.contains(node.handle) { ProgressView().scaleEffect(0.7) }
            if !menus.isEmpty {
                Menu {
                    ForEach(menus) { item in
                        Button(item.title) { manager.treeItemCommand(item.command, node: node, ext: ext, view: view.id) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .contentShape(Rectangle())
        .onTapGesture { tapped(node) }
        .contextMenu {
            ForEach(menus) { item in
                Button(item.title) { manager.treeItemCommand(item.command, node: node, ext: ext, view: view.id) }
            }
            if !node.tooltip.isEmpty {
                Button(preferences.tr("Sao chép mô tả", "Copy tooltip")) { UIPasteboard.general.string = node.tooltip }
            }
            Button(preferences.tr("Sao chép tên", "Copy label")) { UIPasteboard.general.string = node.label }
        }
    }

    @ViewBuilder
    private var titleMenu: some View {
        let context = manager.whenContext(extensionID: ext.id, view: view.id)
        let items = contributions.titleMenus.filter { ExtensionWhen.matches($0.when, context: context) }
        Menu {
            Button {
                Task { await reload() }
            } label: {
                Label(preferences.tr("Làm mới", "Refresh"), systemImage: "arrow.clockwise")
            }
            ForEach(items) { item in
                Button {
                    manager.treeItemCommand(item.command, node: nil, ext: ext, view: view.id)
                } label: {
                    Label(item.title, systemImage: Self.symbol(for: item.icon) ?? "command")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    // MARK: Actions

    private func tapped(_ node: ExtensionTreeNode) {
        if node.hasCommand {
            manager.treeClick(node, ext: ext, view: view.id)
        }
        guard node.state != 0 else { return }
        if expanded.contains(node.handle) {
            expanded.remove(node.handle)
            manager.treeExpanded(node, expanded: false, ext: ext, view: view.id)
        } else {
            expanded.insert(node.handle)
            manager.treeExpanded(node, expanded: true, ext: ext, view: view.id)
            if children[node.handle] == nil { Task { await load(node) } }
        }
    }

    private func load(_ node: ExtensionTreeNode) async {
        loadingHandles.insert(node.handle)
        defer { loadingHandles.remove(node.handle) }
        do {
            let page = try await manager.treeChildren(ext, view: view.id, handle: node.handle)
            children[node.handle] = page.nodes
            for kid in page.nodes where kid.state == 2 {
                expanded.insert(kid.handle)
                await load(kid)
            }
        } catch {
            self.error = error.localizedDescription
            expanded.remove(node.handle)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let page = try await manager.treeChildren(ext, view: view.id, handle: nil)
            error = ""
            roots = page.nodes
            children = [:]
            expanded = []
            for node in page.nodes where node.state == 2 {
                expanded.insert(node.handle)
                await load(node)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Codicon id → SF Symbol for the most common icons; others show no icon.
    static func symbol(for codicon: String) -> String? {
        let id = codicon.split(separator: "~").first.map(String.init) ?? codicon
        let map: [String: String] = [
            "folder": "folder", "folder-opened": "folder", "file": "doc", "file-code": "doc.text", "files": "doc.on.doc",
            "refresh": "arrow.clockwise", "sync": "arrow.triangle.2.circlepath", "add": "plus", "new-file": "doc.badge.plus",
            "new-folder": "folder.badge.plus", "trash": "trash", "edit": "pencil", "gear": "gearshape",
            "settings-gear": "gearshape", "settings": "gearshape", "key": "key", "lock": "lock", "unlock": "lock.open",
            "account": "person.crop.circle", "person": "person", "check": "checkmark", "pass": "checkmark.circle",
            "close": "xmark", "error": "xmark.octagon", "warning": "exclamationmark.triangle", "info": "info.circle",
            "cloud": "cloud", "cloud-download": "icloud.and.arrow.down", "cloud-upload": "icloud.and.arrow.up",
            "database": "cylinder", "server": "server.rack", "globe": "globe", "link": "link", "link-external": "arrow.up.right.square",
            "copy": "doc.on.doc", "play": "play", "debug-start": "play", "run": "play", "stop": "stop", "star": "star",
            "star-full": "star.fill", "heart": "heart", "search": "magnifyingglass", "filter": "line.3.horizontal.decrease",
            "history": "clock.arrow.circlepath", "clock": "clock", "eye": "eye", "eye-closed": "eye.slash", "bell": "bell",
            "comment": "text.bubble", "comment-discussion": "bubble.left.and.bubble.right", "terminal": "terminal",
            "code": "chevron.left.forwardslash.chevron.right", "symbol-method": "function", "symbol-class": "c.square",
            "package": "shippingbox", "extensions": "puzzlepiece.extension", "git-branch": "arrow.triangle.branch",
            "git-commit": "smallcircle.filled.circle", "source-control": "arrow.triangle.branch", "rocket": "paperplane",
            "zap": "bolt", "circle-filled": "circle.fill", "circle-outline": "circle", "loading": "hourglass",
            "credit-card": "creditcard", "graph": "chart.bar", "dashboard": "gauge", "tag": "tag", "list-unordered": "list.bullet",
            "image": "photo", "sparkle": "sparkles", "copilot": "sparkles", "hubot": "cpu", "chip": "cpu"
        ]
        return map[id]
    }
}
