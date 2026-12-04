import CryptoKit
import Foundation
import SwiftUI
import UIKit

public enum WorkspaceMutationEvent: Equatable {
    case upsertFile(relativePath: String, content: String)
    case deleteItem(relativePath: String, isDirectory: Bool)
    case renameItem(oldRelativePath: String, newRelativePath: String, isDirectory: Bool)
    case createDirectory(relativePath: String)
}

public enum ProjectStarterKind: String, CaseIterable, Identifiable {
    case modernWebLanding
    case cppCompetitive
    case pythonAutomation
    case markdownDocs

    public var id: String { rawValue }

    public var folderPrefix: String {
        switch self {
        case .modernWebLanding: return "WebStarter"
        case .cppCompetitive: return "CPPSolution"
        case .pythonAutomation: return "PyBotScript"
        case .markdownDocs: return "DocsMermaid"
        }
    }
}

public struct ClosedTabRecord: Equatable {
    public let fileURL: URL
    public let content: String
    public let languageOverride: CodeLanguage?
    public let isPinned: Bool
    public let selectedRangeLocation: Int

    public init(
        fileURL: URL,
        content: String,
        languageOverride: CodeLanguage? = nil,
        isPinned: Bool = false,
        selectedRangeLocation: Int = 0
    ) {
        self.fileURL = fileURL
        self.content = content
        self.languageOverride = languageOverride
        self.isPinned = isPinned
        self.selectedRangeLocation = selectedRangeLocation
    }
}

/// Shared entry budget of one file-tree scan (so a huge project cannot freeze the explorer). File scope on
/// purpose: it is used from detached tasks and must not inherit WorkspaceManager's main-actor isolation.
final class TreeBudget: @unchecked Sendable {
    var remaining: Int
    init(_ limit: Int) { remaining = limit }
}

@MainActor
public final class WorkspaceManager: ObservableObject {
    @Published public private(set) var rootURL: URL
    @Published public private(set) var workspaceDisplayName: String = "Workspace"
    @Published public private(set) var availableWorkspaces: [URL] = []
    @Published public var statusBannerMessage: String? = nil
    @Published public var lastFolderOpenError: String? = nil
    @Published public var lastFolderOpenSucceeded: Bool = false
    @Published public private(set) var fileTree: [FileNode] = [] {
        didSet { watchShownFolders() }
    }
    @Published public var openTabs: [OpenTab] = []
    @Published public var activeTabID: URL?
    @Published public private(set) var recentlyClosedTabs: [ClosedTabRecord] = []
    @Published public var searchQuery: String = ""
    @Published public var searchResults: [(url: URL, line: Int, preview: String)] = []
    @Published public private(set) var fileStatuses: [String: WorkspaceFileDiffStatus] = [:]

    public var canReopenClosedTab: Bool { !recentlyClosedTabs.isEmpty }

    private var baselineSnapshots: [String: String] = [:]
    private var baselinePartial = false
    private var baselineResetToken = 0
    private var loadGeneration = 0
    private var statusGeneration = 0
    /// Typed text waiting for the slower half of autosave (see `updateActiveContent`): content, and whether it was saved.
    private var pendingAutosave: [URL: (content: String, saved: Bool)] = [:]
    private var pendingAutosaveTask: Task<Void, Never>?
    private var loadedLazyPaths: Set<String> = []
    /// True while a project is being scanned in the background (show a spinner instead of freezing the UI).
    @Published public private(set) var isLoadingWorkspace = false {
        didSet { if oldValue && !isLoadingWorkspace { watchShownFolders() } }
    }
    private var deletedGhostContents: [String: String] = [:]
    private var externalMirroredFolderURL: URL? = nil
    private var externalMirrorHasSecurityScope: Bool = false
    private var directScopedRootURL: URL? = nil
    private var directRootHasSecurityScope: Bool = false
    private var externalSingleFileURLs: [String: (url: URL, hasScope: Bool)] = [:]

    private func releaseExternalSingleFileScopes() {
        for entry in externalSingleFileURLs.values where entry.hasScope {
            entry.url.stopAccessingSecurityScopedResource()
        }
        externalSingleFileURLs.removeAll()
    }

    private func releaseActiveFolderSecurityScopes() {
        if let prevMirror = externalMirroredFolderURL, externalMirrorHasSecurityScope {
            prevMirror.stopAccessingSecurityScopedResource()
        }
        externalMirroredFolderURL = nil
        externalMirrorHasSecurityScope = false

        if let prevDirect = directScopedRootURL, directRootHasSecurityScope {
            prevDirect.stopAccessingSecurityScopedResource()
        }
        directScopedRootURL = nil
        directRootHasSecurityScope = false
    }

    public var onFileSavedOrChanged: (() -> Void)?
    public var onAnyTabSavedWithURL: ((URL, String) -> Void)?
    public var onWorkspaceMutation: ((WorkspaceMutationEvent) -> Void)?
    public var suppressOutboundSyncEvents: Bool = false

    /// Folder that contains every project: Linux's /root (Files › Cityiscoding › root). Each repo is a folder in it.
    public var documentsDirectory: URL {
        AlpineStorage.shared.projectsDirectory
    }

    public var activeTab: OpenTab? {
        guard let activeTabID else { return nil }
        return openTabs.first(where: { $0.id == activeTabID })
    }

    public var totalDecoratedFilesCount: Int {
        fileStatuses.values.filter { $0 != .unchanged }.count
    }

    /// Name of the project (folder in the projects folder = /root) opened last; reopened at launch.
    private static let lastProjectKey = "3012.workspace.lastProject"

    public init() {
        let started = Date()
        defer { LaunchTiming.step("workspace", since: started) }
        AlpineStorage.shared.ensureLayout()
        let docs = AlpineStorage.shared.projectsDirectory
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        // No default "Workspace" project any more: reopen the last repo, else show the whole projects folder
        // (= Linux /root) so every repo in it is visible.
        var start = docs
        if let name = UserDefaults.standard.string(forKey: Self.lastProjectKey), !name.isEmpty, !name.contains("/") {
            let candidate = docs.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue { start = candidate }
        }
        self.rootURL = start
        self.workspaceDisplayName = start == docs ? "~" : start.lastPathComponent
        refreshAvailableWorkspaces()
        loadCurrentWorkspaceAsync(openEntryFile: start != docs)
    }

    /// False for a folder of the projects folder that is not a project (tool folders, app internals, dot folders).
    nonisolated static func isProjectFolderName(_ name: String) -> Bool {
        !name.hasPrefix(".") && !LinuxStorageLayout.nonProjectNames.contains(name)
    }

    public func refreshAvailableWorkspaces() {
        let fm = FileManager.default
        let docs = documentsDirectory
        let items = (try? fm.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var folders: [URL] = []
        for url in items {
            let name = url.lastPathComponent
            if !Self.isProjectFolderName(name) { continue }
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                folders.append(url)
            }
        }
        folders.sort { a, b in
            a.lastPathComponent.localizedCaseInsensitiveCompare(b.lastPathComponent) == .orderedAscending
        }
        availableWorkspaces = folders
    }

    public func createNewProjectWorkspace(named rawName: String) {
        let clean = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        let forbidden: Set<String> = ["", ".", ".."]
        let folderName = forbidden.contains(clean) || !Self.isProjectFolderName(clean)
            ? "Project_\(Int(Date().timeIntervalSince1970) % 10000)" : clean
        let target = documentsDirectory.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        switchWorkspaceFolder(to: target)
    }

    private func openPreferredEntryFile() {
        let flat = flattenFiles(in: fileTree)
        let preferredNames = ["index.html", "main.cpp", "main.c", "main.py", "app.py", "index.js", "main.js", "Tweak.xm", "Tweak.x", "Main.swift", "Package.swift", "README.md"]
        for name in preferredNames {
            if let match = flat.first(where: { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }) {
                openFile(at: match)
                return
            }
        }
        let nonArchiveFiles = flat.filter { !isArchiveOrBinaryExtension($0.pathExtension.lowercased()) }
        // Opening a multi-MB file while the project is still loading is what made big projects hang.
        let small = nonArchiveFiles.first { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size <= 256 * 1024
        }
        if let first = small {
            openFile(at: first)
        }
    }

    private func isArchiveOrBinaryExtension(_ ext: String) -> Bool { Self.isBinaryExtension(ext) }

    nonisolated static func isBinaryExtension(_ ext: String) -> Bool {
        [
            "zip", "rar", "7z", "tar", "gz", "deb", "ipa", "dylib", "o", "a", "so",
            "png", "jpg", "jpeg", "gif", "webp", "ico", "pdf", "woff", "woff2", "ttf", "otf",
            "mp3", "mp4", "mov", "sqlite", "db",
            "p12", "pfx", "cer", "crt", "der", "p8", "key", "mobileprovision", "provisionprofile",
            "keystore", "jks", "exe", "dll", "wasm", "bin", "class", "pyc", "dmg", "pkg"
        ].contains(ext)
    }

    private func persistTabContentIfTextFile(_ tab: OpenTab, emitSync: Bool = true, mirror: Bool = true) {
        let ext = tab.fileURL.pathExtension.lowercased()
        guard !isArchiveOrBinaryExtension(ext) else { return }
        try? tab.content.write(to: tab.fileURL, atomically: true, encoding: .utf8)
        if mirror { syncFileChangeBackToExternalMirror(localFileURL: tab.fileURL, content: tab.content) }
        if emitSync && !suppressOutboundSyncEvents,
           let rel = relativePathIfInsideRoot(tab.fileURL) {
            onWorkspaceMutation?(.upsertFile(relativePath: rel, content: tab.content))
        }
    }

    /// Directories that are listed but not scanned until the user expands them (huge and rarely edited).
    nonisolated static let lazyDirectoryNames: Set<String> = [
        "node_modules", "Pods", ".build", "build", "DerivedData", "__pycache__", ".venv", "venv", ".tox",
        ".gradle", "target", "dist", ".next", ".nuxt", ".cache", ".idea", "site-packages",
        // Tool folders of the Linux home (/root is also the projects folder).
        ".npm", ".local", ".cargo", ".rustup", ".nvm", ".bun", ".deno", ".vscode-server", ".3012-claude",
        ".cityiscoding-trash", ".cityiscoding-recovered", "Alpine", "go"
    ]
    nonisolated static let ignoredNames: Set<String> = [
        ".git", ".DS_Store", "__MACOSX", ".3012meta", ".ExternalMirror", ".3012baseline.json", ".3012deleted.json"
    ]
    /// Directory levels scanned eagerly; deeper folders become lazy stubs.
    nonisolated static let eagerTreeLevels = 8
    /// At most this many entries are listed up front; folders after that load when expanded.
    nonisolated static let eagerTreeBudget = 4000

    /// True while the open folder is the projects folder itself (~ = /root with every repo): it is only listed
    /// one level deep and gets no baseline / change scan (that read every file of every repo).
    var isShowingProjectsFolder: Bool {
        canonicalPath(rootURL) == canonicalPath(documentsDirectory)
    }

    nonisolated static func eagerLevels(root: URL, projects: URL) -> Int {
        canonicalPath(root) == canonicalPath(projects) ? 1 : eagerTreeLevels
    }

    /// Quick synchronous rebuild (file operations). Statuses are recomputed in the background.
    public func reloadTree() {
        var tree = Self.buildTree(directory: rootURL, eagerLevels: Self.eagerLevels(root: rootURL, projects: documentsDirectory),
                                  expandedLazy: loadedLazyPaths, budget: TreeBudget(Self.eagerTreeBudget))
        tree = Self.injectingGhosts(into: tree, root: rootURL, ghostKeys: Set(deletedGhostContents.keys), baselineKeys: baselineSnapshots.keys)
        fileTree = tree
        recomputeAllFileStatuses()
    }

    private func buildNodes(at directory: URL) -> [FileNode] {
        Self.buildTree(directory: directory, eagerLevels: Self.eagerTreeLevels, expandedLazy: [])
    }

    nonisolated static func buildTree(directory: URL, eagerLevels: Int, expandedLazy: Set<String>, budget: TreeBudget? = nil) -> [FileNode] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [])) ?? []
        budget?.remaining -= items.count
        var dirs: [FileNode] = []
        var files: [FileNode] = []
        for url in items {
            let name = url.lastPathComponent
            if ignoredNames.contains(name) { continue }
            let vals = try? url.resourceValues(forKeys: keys)
            let isDir = vals?.isDirectory ?? false
            let isSym = vals?.isSymbolicLink ?? false
            if isDir && !isSym {
                let expanded = expandedLazy.contains(url.standardizedFileURL.path)
                if expanded {
                    dirs.append(FileNode(url: url, isDirectory: true, children: buildTree(directory: url, eagerLevels: 1, expandedLazy: expandedLazy, budget: budget)))
                } else if eagerLevels <= 1 || lazyDirectoryNames.contains(name) || (budget?.remaining ?? 1) <= 0 {
                    dirs.append(FileNode(url: url, isDirectory: true, children: [], isLazy: true))
                } else {
                    dirs.append(FileNode(url: url, isDirectory: true, children: buildTree(directory: url, eagerLevels: eagerLevels - 1, expandedLazy: expandedLazy, budget: budget)))
                }
            } else if !isDir {
                files.append(FileNode(url: url, isDirectory: false, isDeletedGhost: false, children: nil))
            }
        }
        dirs.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        files.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return dirs + files
    }

    /// Adds red "deleted" ghost entries (files that were in the baseline or recently deleted) without any per-file disk access.
    nonisolated static func injectingGhosts(into tree: [FileNode], root: URL, ghostKeys: Set<String>, baselineKeys: Dictionary<String, String>.Keys) -> [FileNode] {
        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        func rel(_ url: URL) -> String? {
            let p = url.standardizedFileURL.path
            return p.hasPrefix(rootPrefix) ? String(p.dropFirst(rootPrefix.count)) : nil
        }
        var existing = Set<String>()
        var lazyPrefixes: [String] = []
        func collect(_ nodes: [FileNode]) {
            for node in nodes {
                guard let r = rel(node.url) else { continue }
                if node.isDirectory {
                    if node.isLazy { lazyPrefixes.append(r + "/") }
                    collect(node.children ?? [])
                } else if !node.isDeletedGhost {
                    existing.insert(r)
                }
            }
        }
        collect(tree)
        var missing = ghostKeys
        for key in baselineKeys where !existing.contains(key) && !lazyPrefixes.contains(where: { key.hasPrefix($0) }) {
            missing.insert(key)
        }
        guard !missing.isEmpty else { return tree }
        var byParent: [String: [URL]] = [:]
        for key in missing {
            let url = root.appendingPathComponent(key)
            byParent[url.deletingLastPathComponent().standardizedFileURL.path, default: []].append(url)
        }
        func insert(_ nodes: [FileNode], directory: URL) -> [FileNode] {
            var result = nodes.map { node -> FileNode in
                guard node.isDirectory, !node.isLazy, let children = node.children else { return node }
                var copy = node
                copy.children = insert(children, directory: node.url)
                return copy
            }
            if let ghosts = byParent[directory.standardizedFileURL.path] {
                let names = Set(result.map { $0.name.lowercased() })
                for url in ghosts.sorted(by: { $0.path < $1.path }) where !names.contains(url.lastPathComponent.lowercased()) {
                    result.append(FileNode(url: url, isDirectory: false, isDeletedGhost: true, children: nil))
                }
                let dirs = result.filter { $0.isDirectory }
                let files = result.filter { !$0.isDirectory }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                result = dirs + files
            }
            return result
        }
        return insert(tree, directory: root)
    }

    nonisolated static func replacingChildren(in nodes: [FileNode], of url: URL, with children: [FileNode]) -> [FileNode] {
        nodes.map { node in
            guard node.isDirectory else { return node }
            var copy = node
            if node.url.standardizedFileURL == url.standardizedFileURL {
                copy.children = children
                copy.isLazy = false
            } else if let kids = node.children, !kids.isEmpty {
                copy.children = replacingChildren(in: kids, of: url, with: children)
            }
            return copy
        }
    }

    // MARK: - Automatic refresh (no Reload button needed)

    private lazy var treeWatcher = WorkspaceTreeWatcher { [weak self] in Task { @MainActor in self?.refreshTreeFromDisk() } }
    private var treeRefreshRunning = false
    private var treeRefreshAgain = false
    private var watchesAppActivation = false

    /// The root and every folder whose content is on screen (expanded or listed eagerly), shallowest first.
    private func watchShownFolders() {
        guard !isLoadingWorkspace else { return }
        if !watchesAppActivation {
            watchesAppActivation = true
            // Changes made while the app was in the background (Files app, another app) show up on return.
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshTreeFromDisk() }
            }
        }
        var folders = [rootURL.standardizedFileURL.path]
        var level = fileTree
        while !level.isEmpty, folders.count < 64 {
            var next: [FileNode] = []
            for node in level where node.isDirectory && !node.isLazy && !node.isDeletedGhost {
                folders.append(node.url.standardizedFileURL.path)
                next += node.children ?? []
            }
            level = next
        }
        treeWatcher.watch(folders)
    }

    /// Rebuilds the listing off the main thread after a change on disk and publishes it only when it differs, so a
    /// busy folder (npm install, a build) costs one background scan per burst and no redraw when nothing moved.
    func refreshTreeFromDisk() {
        guard !isLoadingWorkspace else { return }
        if !isShowingProjectsFolder, !FileManager.default.fileExists(atPath: rootURL.path) {
            closeDeletedWorkspace()
            return
        }
        guard !treeRefreshRunning else { treeRefreshAgain = true; return }
        treeRefreshRunning = true
        let root = rootURL
        let levels = Self.eagerLevels(root: rootURL, projects: documentsDirectory)
        let lazy = loadedLazyPaths
        let generation = loadGeneration
        Task.detached(priority: .utility) { [weak self] in
            let tree = Self.buildTree(directory: root, eagerLevels: levels, expandedLazy: lazy, budget: TreeBudget(Self.eagerTreeBudget))
            await MainActor.run {
                guard let self else { return }
                self.treeRefreshRunning = false
                if generation == self.loadGeneration, root == self.rootURL {
                    let withGhosts = Self.injectingGhosts(into: tree, root: root, ghostKeys: Set(self.deletedGhostContents.keys),
                                                          baselineKeys: self.baselineSnapshots.keys)
                    if withGhosts != self.fileTree {
                        self.fileTree = withGhosts
                        self.recomputeAllFileStatuses()
                    }
                    if self.isShowingProjectsFolder { self.refreshAvailableWorkspaces() }
                }
                if self.treeRefreshAgain {
                    self.treeRefreshAgain = false
                    self.refreshTreeFromDisk()
                }
            }
        }
    }

    /// Called by the explorer when a lazy folder (node_modules, build...) is expanded.
    public func loadLazyChildren(of node: FileNode) {
        guard node.isLazy else { return }
        let url = node.url
        loadedLazyPaths.insert(url.standardizedFileURL.path)
        Task.detached(priority: .userInitiated) { [weak self] in
            let kids = Self.buildTree(directory: url, eagerLevels: 1, expandedLazy: [])
            await MainActor.run {
                guard let self else { return }
                self.fileTree = Self.replacingChildren(in: self.fileTree, of: url, with: kids)
            }
        }
    }

    // MARK: - Background project loading (keeps the UI responsive when switching to a big project)

    /// Loads baseline + tree + diff statuses off the main thread, then publishes them in one go.
    private func loadCurrentWorkspaceAsync(openEntryFile: Bool) {
        loadGeneration &+= 1
        let generation = loadGeneration
        let root = rootURL
        isLoadingWorkspace = true
        baselineSnapshots = [:]
        deletedGhostContents = [:]
        baselinePartial = false
        loadedLazyPaths = []
        fileStatuses = [:]
        fileTree = []
        let projects = documentsDirectory
        Task.detached(priority: .userInitiated) { [weak self] in
            // ~ itself (every repo): list it, but do not read every file of every repo for change markers.
            let wholeHome = Self.canonicalPath(root) == Self.canonicalPath(projects)
            let meta: (baseline: [String: String], ghosts: [String: String], partial: Bool, seeded: Bool) =
                wholeHome ? ([:], [:], true, true) : Self.loadOrSeedMeta(root: root)
            var tree = Self.buildTree(directory: root, eagerLevels: Self.eagerLevels(root: root, projects: projects),
                                      expandedLazy: [], budget: TreeBudget(Self.eagerTreeBudget))
            tree = Self.injectingGhosts(into: tree, root: root, ghostKeys: Set(meta.ghosts.keys), baselineKeys: meta.baseline.keys)
            let statuses = meta.seeded
                ? [:]
                : Self.computeStatuses(root: root, baseline: meta.baseline, ghosts: meta.ghosts, partial: meta.partial, openContents: [:])
            await MainActor.run {
                guard let self, generation == self.loadGeneration else { return }
                self.baselineSnapshots = meta.baseline
                self.deletedGhostContents = meta.ghosts
                self.baselinePartial = meta.partial
                self.fileTree = tree
                self.fileStatuses = statuses
                self.statusGeneration &+= 1
                self.isLoadingWorkspace = false
                if openEntryFile { self.openPreferredEntryFile() }
            }
        }
    }

    nonisolated static func loadOrSeedMeta(root: URL) -> (baseline: [String: String], ghosts: [String: String], partial: Bool, seeded: Bool) {
        let fm = FileManager.default
        let metaDir = metaDirectory(for: root)
        var ghosts: [String: String] = [:]
        if let data = (try? Data(contentsOf: metaDir.appendingPathComponent("deleted.json"))) ?? (try? Data(contentsOf: root.appendingPathComponent(".3012deleted.json"))),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            ghosts = decoded
        }
        let partialMarker = metaDir.appendingPathComponent("baseline.partial")
        if let data = (try? Data(contentsOf: metaDir.appendingPathComponent("baseline.json"))) ?? (try? Data(contentsOf: root.appendingPathComponent(".3012baseline.json"))),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            return (decoded, ghosts, fm.fileExists(atPath: partialMarker.path), false)
        }
        let snap = diskTextSnapshot(root: root, limitFiles: 1500, limitBytes: 12 * 1024 * 1024)
        if let data = try? JSONEncoder().encode(snap.files) {
            try? data.write(to: metaDir.appendingPathComponent("baseline.json"), options: .atomic)
        }
        if snap.truncated { try? Data().write(to: partialMarker) } else { try? fm.removeItem(at: partialMarker) }
        return (snap.files, ghosts, snap.truncated, true)
    }

    /// Reads text files under `root` (skipping heavy/ignored folders and big or binary files), bounded in count and bytes.
    nonisolated static func diskTextSnapshot(root: URL, limitFiles: Int, limitBytes: Int) -> (files: [String: String], truncated: Bool) {
        var map: [String: String] = [:]
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else { return (map, false) }
        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var total = 0
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if ignoredNames.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            let vals = try? url.resourceValues(forKeys: Set(keys))
            if vals?.isSymbolicLink == true { continue }
            if vals?.isDirectory == true {
                if lazyDirectoryNames.contains(name) { enumerator.skipDescendants() }
                continue
            }
            if (vals?.fileSize ?? 0) > 512_000 || isBinaryExtension(url.pathExtension.lowercased()) { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if map.count >= limitFiles || total + text.utf8.count > limitBytes { return (map, true) }
            let p = url.standardizedFileURL.path
            var rel = p.hasPrefix(rootPrefix) ? String(p.dropFirst(rootPrefix.count)) : canonicalPath(url)
            if rel.hasPrefix(rootPrefix) { rel = String(rel.dropFirst(rootPrefix.count)) }
            if rel.isEmpty { continue }
            total += text.utf8.count
            map[rel] = text
        }
        return (map, false)
    }

    nonisolated static func computeStatuses(
        root: URL,
        baseline: [String: String],
        ghosts: [String: String],
        partial: Bool,
        openContents: [String: String]
    ) -> [String: WorkspaceFileDiffStatus] {
        let disk = diskTextSnapshot(root: root, limitFiles: 1500, limitBytes: 12 * 1024 * 1024).files
        var updated: [String: WorkspaceFileDiffStatus] = [:]
        for (rel, diskContent) in disk {
            // A truncated baseline cannot tell "new" from "not recorded": do not flag unknown files.
            if partial && baseline[rel] == nil { continue }
            let status = WorkspaceFileDiffStatus.classify(baselineContent: baseline[rel], currentContent: openContents[rel] ?? diskContent)
            if status != .unchanged { updated[rel] = status }
        }
        let fm = FileManager.default
        let candidates = Set(ghosts.keys).union(baseline.keys.filter { disk[$0] == nil })
        for rel in candidates where disk[rel] == nil {
            let exists = fm.fileExists(atPath: root.appendingPathComponent(rel).path)
            if !exists || ghosts[rel] != nil { updated[rel] = .deleted }
        }
        return updated
    }

    public func flattenFiles(in nodes: [FileNode]) -> [URL] {
        var result: [URL] = []
        for node in nodes {
            if node.isDeletedGhost { continue }
            if node.isDirectory, let children = node.children {
                result.append(contentsOf: flattenFiles(in: children))
            } else {
                result.append(node.url)
            }
        }
        return result
    }

    nonisolated public static func canonicalPath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            path = String(path.dropFirst("/private".count))
        }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private func canonicalPath(_ url: URL) -> String {
        Self.canonicalPath(url)
    }

    public func relativePathIfInsideRoot(_ url: URL) -> String? {
        // Fast path without any file system access (called for every explorer row).
        let rootPath = rootURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let plain = url.standardizedFileURL.path
        if plain.hasPrefix(prefix) {
            let rel = String(plain.dropFirst(prefix.count))
            return rel.isEmpty ? nil : rel
        }
        let rootCanonical = canonicalPath(rootURL)
        let targetCanonical = canonicalPath(url)
        let rootPrefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
        if targetCanonical.hasPrefix(rootPrefix) {
            let rel = String(targetCanonical.dropFirst(rootPrefix.count))
            return rel.isEmpty ? nil : rel
        }
        return nil
    }

    public func relativePath(for url: URL) -> String {
        relativePathIfInsideRoot(url) ?? url.lastPathComponent
    }

    public func workspaceSummaryTree() -> String {
        let urls = flattenFiles(in: fileTree)
        if urls.isEmpty { return "(Empty workspace)" }
        return urls.map { "- \(relativePath(for: $0))" }.joined(separator: "\n")
    }

    public func openFile(at url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "zip" {
            extractZipAtURL(url)
            return
        }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDir {
            switchWorkspaceFolder(to: url)
            return
        }
        if let existing = openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) {
            activeTabID = existing.id
            return
        }
        let text: String
        if isArchiveOrBinaryExtension(ext) {
            text = "// [Binary / Archive File: \(url.lastPathComponent)]\n// Không thể hiển thị trực tiếp dưới dạng văn bản."
        } else {
            text = readTextWithEncodingFallback(from: url) ?? ""
        }
        recentlyClosedTabs.removeAll { $0.fileURL.standardizedFileURL == url.standardizedFileURL }
        let tab = OpenTab(fileURL: url, content: text)
        let insertIdx = openTabs.firstIndex(where: { !$0.isPinned }) ?? openTabs.count
        openTabs.insert(tab, at: insertIdx)
        activeTabID = tab.id
    }

    private func readTextWithEncodingFallback(from url: URL) -> String? {
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            return utf8
        }
        if let utf16 = try? String(contentsOf: url, encoding: .utf16) {
            return utf16
        }
        if let latin1 = try? String(contentsOf: url, encoding: .isoLatin1) {
            return latin1
        }
        return nil
    }

    public func updateActiveContent(_ newText: String, selectedRange: NSRange? = nil, autoSave: Bool = true) {
        guard let activeTabID,
              let idx = openTabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        openTabs[idx].content = newText
        if let selectedRange {
            openTabs[idx].selectedRangeLocation = selectedRange.location
            openTabs[idx].selectedRangeLength = selectedRange.length
        }
        // Every keystroke reaches the file on disk at once (terminals, the VM's shared folders and Run read it). The
        // costlier half waits until typing pauses: the copy into a linked external folder (NSFileCoordinator), the
        // sync event (PC sync, SFTP mirror) and the diff decoration, which re-splits the whole file into lines. Live
        // reload and the SFTP copy also follow from onAnyTabSavedWithURL's own debounce, so they are not triggered
        // here for each character any more.
        if autoSave {
            persistTabContentIfTextFile(openTabs[idx], emitSync: false, mirror: false)
            openTabs[idx].savedContent = newText
            onAnyTabSavedWithURL?(openTabs[idx].fileURL, newText)
        }
        scheduleAutosaveSideEffects(url: openTabs[idx].fileURL, content: newText, saved: autoSave)
    }

    private func scheduleAutosaveSideEffects(url: URL, content: String, saved: Bool) {
        let previous = pendingAutosave[url]?.saved ?? false
        pendingAutosave[url] = (content, saved || previous)
        pendingAutosaveTask?.cancel()
        pendingAutosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            self?.flushAutosaveSideEffects()
        }
    }

    /// Runs what autosave left for a pause in typing. Also called before a tab closes, an explicit save and a
    /// workspace switch, so nothing is left pending against the wrong folder.
    public func flushAutosaveSideEffects() {
        pendingAutosaveTask?.cancel()
        pendingAutosaveTask = nil
        let batch = pendingAutosave
        pendingAutosave.removeAll()
        for (url, entry) in batch {
            if entry.saved {
                syncFileChangeBackToExternalMirror(localFileURL: url, content: entry.content)
                if !suppressOutboundSyncEvents, let rel = relativePathIfInsideRoot(url) {
                    onWorkspaceMutation?(.upsertFile(relativePath: rel, content: entry.content))
                }
            }
            updateSingleFileStatus(for: url, liveContent: entry.content)
        }
    }

    public func updateSelectionOnly(_ range: NSRange) {
        guard let activeTabID,
              let idx = openTabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        openTabs[idx].selectedRangeLocation = range.location
        openTabs[idx].selectedRangeLength = range.length
    }

    public func setLanguageOverrideForActiveTab(_ overrideLanguage: CodeLanguage?) {
        guard let activeTabID,
              let idx = openTabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        openTabs[idx].languageOverride = overrideLanguage
    }

    public func selectedSnippetInActiveTab() -> String? {
        guard let tab = activeTab, tab.selectedRangeLength > 0 else { return nil }
        let ns = tab.content as NSString
        let safeLoc = max(0, min(tab.selectedRangeLocation, ns.length))
        let safeLen = max(0, min(tab.selectedRangeLength, ns.length - safeLoc))
        guard safeLen > 0 else { return nil }
        return ns.substring(with: NSRange(location: safeLoc, length: safeLen))
    }

    public func saveActiveTab() {
        flushAutosaveSideEffects()
        guard let activeTabID,
              let idx = openTabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        persistTabContentIfTextFile(openTabs[idx])
        openTabs[idx].savedContent = openTabs[idx].content
        if relativePathIfInsideRoot(openTabs[idx].fileURL) != nil {
            updateSingleFileStatus(for: openTabs[idx].fileURL, liveContent: openTabs[idx].content)
        }
        onFileSavedOrChanged?()
        onAnyTabSavedWithURL?(openTabs[idx].fileURL, openTabs[idx].content)
        ProjectMapService.shared.noteEdited()
    }

    public func saveAllTabs() {
        var didSaveAny = false
        for idx in openTabs.indices {
            guard openTabs[idx].isDirty else { continue }
            persistTabContentIfTextFile(openTabs[idx])
            openTabs[idx].savedContent = openTabs[idx].content
            onAnyTabSavedWithURL?(openTabs[idx].fileURL, openTabs[idx].content)
            didSaveAny = true
        }
        if didSaveAny {
            recomputeAllFileStatuses()
            onFileSavedOrChanged?()
            ProjectMapService.shared.noteEdited()
        }
    }

    private func recordClosedTab(_ tab: OpenTab) {
        let std = tab.fileURL.standardizedFileURL
        recentlyClosedTabs.removeAll { $0.fileURL.standardizedFileURL == std }
        recentlyClosedTabs.insert(
            ClosedTabRecord(
                fileURL: tab.fileURL,
                content: tab.content,
                languageOverride: tab.languageOverride,
                isPinned: tab.isPinned,
                selectedRangeLocation: tab.selectedRangeLocation
            ),
            at: 0
        )
        if recentlyClosedTabs.count > 25 {
            recentlyClosedTabs.removeLast(recentlyClosedTabs.count - 25)
        }
    }

    public func togglePinTab(_ tabID: URL) {
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        openTabs[idx].isPinned.toggle()
        let pinned = openTabs.filter { $0.isPinned }
        let unpinned = openTabs.filter { !$0.isPinned }
        openTabs = pinned + unpinned
    }

    public func closeTab(_ tabID: URL) {
        flushAutosaveSideEffects()
        guard let idx = openTabs.firstIndex(where: { $0.id == tabID }) else { return }
        let closing = openTabs[idx]
        if closing.isDirty {
            persistTabContentIfTextFile(closing)
        }
        recordClosedTab(closing)
        openTabs.remove(at: idx)
        if activeTabID == tabID {
            if openTabs.indices.contains(idx) {
                activeTabID = openTabs[idx].id
            } else {
                activeTabID = openTabs.first?.id
            }
        }
    }

    public func closeOtherTabs(keeping tabID: URL) {
        let toClose = openTabs.filter { $0.id != tabID && !$0.isPinned }
        for tab in toClose {
            if tab.isDirty {
                persistTabContentIfTextFile(tab)
            }
            recordClosedTab(tab)
        }
        openTabs.removeAll { $0.id != tabID && !$0.isPinned }
        if !openTabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = openTabs.first(where: { $0.id == tabID })?.id ?? openTabs.first?.id
        }
    }

    public func closeAllTabs() {
        let hasUnpinned = openTabs.contains { !$0.isPinned }
        let toClose = hasUnpinned ? openTabs.filter { !$0.isPinned } : openTabs
        for tab in toClose {
            if tab.isDirty {
                persistTabContentIfTextFile(tab)
            }
            recordClosedTab(tab)
        }
        if hasUnpinned {
            openTabs.removeAll { !$0.isPinned }
            if let current = activeTabID, !openTabs.contains(where: { $0.id == current }) {
                activeTabID = openTabs.first?.id
            }
        } else {
            openTabs.removeAll()
            activeTabID = nil
        }
    }

    public func reopenLastClosedTab() {
        guard !recentlyClosedTabs.isEmpty else { return }
        let record = recentlyClosedTabs.removeFirst()
        let fm = FileManager.default
        if !fm.fileExists(atPath: record.fileURL.path),
           !isArchiveOrBinaryExtension(record.fileURL.pathExtension.lowercased()) {
            let parent = record.fileURL.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try? record.content.write(to: record.fileURL, atomically: true, encoding: .utf8)
            syncFileChangeBackToExternalMirror(localFileURL: record.fileURL, content: record.content)
            reloadTree()
        }
        if let existingIdx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == record.fileURL.standardizedFileURL }) {
            openTabs[existingIdx].languageOverride = record.languageOverride
            openTabs[existingIdx].selectedRangeLocation = record.selectedRangeLocation
            activeTabID = openTabs[existingIdx].id
            return
        }
        let diskText = readTextWithEncodingFallback(from: record.fileURL) ?? record.content
        var restored = OpenTab(
            fileURL: record.fileURL,
            content: diskText,
            languageOverride: record.languageOverride,
            isPinned: record.isPinned
        )
        restored.selectedRangeLocation = record.selectedRangeLocation
        if restored.isPinned {
            openTabs.insert(restored, at: 0)
        } else {
            let insertIdx = openTabs.firstIndex(where: { !$0.isPinned }) ?? openTabs.count
            openTabs.insert(restored, at: insertIdx)
        }
        activeTabID = restored.id
    }

    public func moveTabToFront(_ tabID: URL) {
        let stdID = tabID.standardizedFileURL
        guard let idx = openTabs.firstIndex(where: { $0.id == stdID || $0.id == tabID }) else {
            return
        }
        let tab = openTabs.remove(at: idx)
        if tab.isPinned {
            openTabs.insert(tab, at: 0)
        } else {
            let insertIdx = openTabs.firstIndex(where: { !$0.isPinned }) ?? openTabs.count
            openTabs.insert(tab, at: insertIdx)
        }
        activeTabID = tab.id
    }

    private func sanitizedSafeRelativePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !trimmed.isEmpty, !trimmed.contains("\\") else { return nil }
        let parts = trimmed.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return nil }
        return parts.joined(separator: "/")
    }

    @discardableResult
    public func createFile(named rawName: String, in directory: URL? = nil, initialContent: String? = nil) -> URL? {
        guard let safeName = sanitizedSafeRelativePath(rawName) else { return nil }
        let parent = directory ?? rootURL
        let target = parent.appendingPathComponent(safeName)
        let targetCanonical = canonicalPath(target)
        let rootCanonical = canonicalPath(rootURL)
        let parentCanonical = canonicalPath(parent)
        guard targetCanonical.hasPrefix(rootCanonical + "/") || targetCanonical.hasPrefix(parentCanonical + "/") else {
            return nil
        }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        var targetIsDir: ObjCBool = false
        if initialContent == nil,
           FileManager.default.fileExists(atPath: target.path, isDirectory: &targetIsDir) {
            if !targetIsDir.boolValue {
                reloadTree()
                openFile(at: target)
                return target
            }
            return nil
        }
        let rel = relativePath(for: target)
        deletedGhostContents.removeValue(forKey: rel)
        saveDeletedGhostsMeta()
        let lang = CodeLanguage.detect(from: target)
        let body = initialContent ?? lang.starterTemplate
        do {
            try body.write(to: target, atomically: true, encoding: .utf8)
            syncFileChangeBackToExternalMirror(localFileURL: target, content: body)
            reloadTree()
            openFile(at: target)
            onFileSavedOrChanged?()
            if !suppressOutboundSyncEvents, let insideRel = relativePathIfInsideRoot(target) {
                onWorkspaceMutation?(.upsertFile(relativePath: insideRel, content: body))
            }
            return target
        } catch {
            return nil
        }
    }

    public func applyAgentFileEdit(relativePath: String, newContent: String) {
        guard let cleaned = sanitizedSafeRelativePath(relativePath) else { return }
        ProjectMapService.shared.noteEdited()
        let targetURL = rootURL.appendingPathComponent(cleaned)
        guard canonicalPath(targetURL).hasPrefix(canonicalPath(rootURL) + "/") else { return }
        let parent = targetURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if let existing = openTabs.first(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL })?.content
            ?? (try? String(contentsOf: targetURL, encoding: .utf8)),
           existing != newContent {
            FileTimelineAndArchiveService.shared.recordSnapshot(for: targetURL, content: existing, label: "AI Agent")
        }
        try? newContent.write(to: targetURL, atomically: true, encoding: .utf8)
        syncFileChangeBackToExternalMirror(localFileURL: targetURL, content: newContent)

        if let idx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL }) {
            openTabs[idx].content = newContent
            openTabs[idx].savedContent = newContent
            activeTabID = openTabs[idx].id
        } else {
            reloadTree()
            openFile(at: targetURL)
            if !suppressOutboundSyncEvents {
                onWorkspaceMutation?(.upsertFile(relativePath: cleaned, content: newContent))
            }
            return
        }
        reloadTree()
        onFileSavedOrChanged?()
        if !suppressOutboundSyncEvents {
            onWorkspaceMutation?(.upsertFile(relativePath: cleaned, content: newContent))
        }
    }

    public func createFolder(named rawName: String, in directory: URL? = nil) {
        guard let safeName = sanitizedSafeRelativePath(rawName) else { return }
        let parent = directory ?? rootURL
        let target = parent.appendingPathComponent(safeName, isDirectory: true)
        let targetCanonical = canonicalPath(target)
        guard targetCanonical.hasPrefix(canonicalPath(rootURL) + "/") || targetCanonical.hasPrefix(canonicalPath(parent) + "/") else {
            return
        }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let rel = relativePathIfInsideRoot(target) ?? relativePath(for: target)
        if let externalRoot = externalMirroredFolderURL, !rel.isEmpty {
            try? FileManager.default.createDirectory(at: externalRoot.appendingPathComponent(rel, isDirectory: true), withIntermediateDirectories: true)
        }
        reloadTree()
        if !suppressOutboundSyncEvents, let insideRel = relativePathIfInsideRoot(target) {
            onWorkspaceMutation?(.createDirectory(relativePath: insideRel))
        }
    }

    public func deleteItem(at url: URL) {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let stdPath = url.standardizedFileURL.path
        let prefixPath = stdPath + "/"
        let rel = relativePath(for: url)
        let insideRel = relativePathIfInsideRoot(url)

        // A whole project (a repository, or a folder of the projects list) is not a change to show as deleted files.
        let isProject = isDir && (isShowingProjectsFolder || FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path))
        if isProject {
            let before = deletedGhostContents.count
            deletedGhostContents = deletedGhostContents.filter { $0.key != rel && !$0.key.hasPrefix(rel + "/") }
            if deletedGhostContents.count != before { saveDeletedGhostsMeta() }
        }
        if isDir {
            if !isProject, let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                var savedGhosts = 0
                var visited = 0
                for case let childURL as URL in enumerator {
                    visited += 1
                    if visited > 2000 { break }
                    let childName = childURL.lastPathComponent
                    if childName == ".git" || childName == ".DS_Store" || childName == "__MACOSX" {
                        enumerator.skipDescendants()
                        continue
                    }
                    let childIsDir = (try? childURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    guard !childIsDir else { continue }
                    let childRel = relativePath(for: childURL)
                    if let content = openTabs.first(where: { $0.fileURL.standardizedFileURL == childURL.standardizedFileURL })?.content
                        ?? (try? String(contentsOf: childURL, encoding: .utf8)) {
                        deletedGhostContents[childRel] = content
                        savedGhosts += 1
                    }
                    if savedGhosts >= 50 { break }
                }
                saveDeletedGhostsMeta()
            }
            openTabs.removeAll { tab in
                let tPath = tab.fileURL.standardizedFileURL.path
                return tPath == stdPath || tPath.hasPrefix(prefixPath)
            }
            recentlyClosedTabs.removeAll { rec in
                let rPath = rec.fileURL.standardizedFileURL.path
                return rPath == stdPath || rPath.hasPrefix(prefixPath)
            }
            if let activeID = activeTabID, !openTabs.contains(where: { $0.id == activeID }) {
                activeTabID = openTabs.last?.id
            }
            let linkedKeysToRemove = externalSingleFileURLs.keys.filter { $0 == stdPath || $0.hasPrefix(prefixPath) }
            for key in linkedKeysToRemove {
                if let entry = externalSingleFileURLs.removeValue(forKey: key), entry.hasScope {
                    entry.url.stopAccessingSecurityScopedResource()
                }
            }
        } else {
            let priorContent = openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL })?.content
                ?? (try? String(contentsOf: url, encoding: .utf8))
                ?? baselineSnapshots[rel]
                ?? ""
            deletedGhostContents[rel] = priorContent
            saveDeletedGhostsMeta()
            if let tab = openTabs.first(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) {
                openTabs.removeAll { $0.id == tab.id }
                if activeTabID == tab.id {
                    activeTabID = openTabs.last?.id
                }
            }
            recentlyClosedTabs.removeAll { $0.fileURL.standardizedFileURL == url.standardizedFileURL }
            if let entry = externalSingleFileURLs.removeValue(forKey: stdPath), entry.hasScope {
                entry.url.stopAccessingSecurityScopedResource()
            }
        }

        if let externalRoot = externalMirroredFolderURL, let insideRel {
            let extTarget = externalRoot.appendingPathComponent(insideRel)
            try? FileManager.default.removeItem(at: extTarget)
        }
        Self.removeQuickly(url)
        reloadTree()
        if isDir && isShowingProjectsFolder { refreshAvailableWorkspaces() }
        onFileSavedOrChanged?()
        if !suppressOutboundSyncEvents, let insideRel {
            onWorkspaceMutation?(.deleteItem(relativePath: insideRel, isDirectory: isDir))
        }
    }

    /// Takes an item out of the folder at once: it is renamed into the app's temporary folder (same disk, so
    /// instant even for a project with node_modules) and erased there in the background.
    nonisolated static func removeQuickly(_ url: URL) {
        let fm = FileManager.default
        let trash = fm.temporaryDirectory.appendingPathComponent("deleted-" + UUID().uuidString, isDirectory: true)
        if (try? fm.moveItem(at: url, to: trash)) != nil {
            Task.detached(priority: .background) { try? FileManager.default.removeItem(at: trash) }
        } else {
            try? fm.removeItem(at: url)
        }
    }

    /// The open project was deleted (terminal, Files app, another device): its tabs and change marks go and the
    /// projects folder is shown, instead of a tree of a folder that no longer exists. Tabs are dropped before the
    /// switch so saving them cannot recreate the folder.
    private func closeDeletedWorkspace() {
        openTabs.removeAll()
        activeTabID = nil
        recentlyClosedTabs.removeAll()
        deletedGhostContents = [:]
        baselineSnapshots = [:]
        fileStatuses = [:]
        switchWorkspaceFolder(to: documentsDirectory)
        refreshAvailableWorkspaces()
    }

    /// Copies a file or folder into `directory`, under a free name.
    public func copyItem(at url: URL, into directory: URL) {
        let rootPath = canonicalPath(rootURL)
        let target = canonicalPath(directory)
        guard target == rootPath || target.hasPrefix(rootPath + "/"), !(target + "/").hasPrefix(canonicalPath(url) + "/") else { return }
        let name = ExplorerState.copyName(url.lastPathComponent) {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        let dest = directory.appendingPathComponent(name)
        guard (try? FileManager.default.copyItem(at: url, to: dest)) != nil else { return }
        reloadTree()
        onFileSavedOrChanged?()
        if !suppressOutboundSyncEvents, let rel = relativePathIfInsideRoot(dest),
           let content = try? String(contentsOf: dest, encoding: .utf8) {
            onWorkspaceMutation?(.upsertFile(relativePath: rel, content: content))
        }
    }

    public func restoreDeletedFile(at url: URL) {
        let rel = relativePath(for: url)
        let restoredBody = deletedGhostContents[rel] ?? baselineSnapshots[rel] ?? ""
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try? restoredBody.write(to: url, atomically: true, encoding: .utf8)
        syncFileChangeBackToExternalMirror(localFileURL: url, content: restoredBody)
        deletedGhostContents.removeValue(forKey: rel)
        saveDeletedGhostsMeta()
        reloadTree()
        openFile(at: url)
        onFileSavedOrChanged?()
        if !suppressOutboundSyncEvents, let insideRel = relativePathIfInsideRoot(url) {
            onWorkspaceMutation?(.upsertFile(relativePath: insideRel, content: restoredBody))
        }
    }

    public func dismissDeletedGhost(at url: URL) {
        let rel = relativePath(for: url)
        deletedGhostContents.removeValue(forKey: rel)
        baselineSnapshots.removeValue(forKey: rel)
        saveDeletedGhostsMeta()
        saveBaselineMeta()
        reloadTree()
    }

    public func renameItem(at url: URL, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              trimmed != url.lastPathComponent,
              !trimmed.contains("/"),
              !trimmed.contains("\\") else { return }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let dest = url.deletingLastPathComponent().appendingPathComponent(trimmed)
        let before = relativePath(for: url)
        if relocateItem(at: url, to: dest) {
            ExplorerStateStore.shared.moved(from: before, to: relativePath(for: dest))
        }
    }

    /// Renames or moves a file or folder inside the project, keeping open tabs and change marks attached to it.
    @discardableResult
    public func relocateItem(at url: URL, to dest: URL) -> Bool {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let trimmed = dest.lastPathComponent
        let rootPath = canonicalPath(rootURL)
        guard canonicalPath(url).hasPrefix(rootPath + "/"), canonicalPath(dest).hasPrefix(rootPath + "/"),
              url.standardizedFileURL != dest.standardizedFileURL || url.lastPathComponent != dest.lastPathComponent else { return false }
        let isCaseOnlyRename = url.deletingLastPathComponent().standardizedFileURL == dest.deletingLastPathComponent().standardizedFileURL
            && url.lastPathComponent.lowercased() == trimmed.lowercased()
        if !isCaseOnlyRename && FileManager.default.fileExists(atPath: dest.path) {
            return false
        }
        let oldStd = url.standardizedFileURL.path
        let oldPrefix = oldStd + "/"
        let oldRel = relativePath(for: url)
        let newRel = relativePath(for: dest)
        let insideOldBeforeMove = relativePathIfInsideRoot(url)

        do {
            if isCaseOnlyRename && FileManager.default.fileExists(atPath: dest.path) {
                // Case-insensitive APFS requires a two-step move for case-only renames (e.g. test.c -> Test.c)
                let tempURL = url.deletingLastPathComponent()
                    .appendingPathComponent(".3012_rename_\(UUID().uuidString)_\(trimmed)")
                try FileManager.default.moveItem(at: url, to: tempURL)
                try FileManager.default.moveItem(at: tempURL, to: dest)
            } else {
                try FileManager.default.moveItem(at: url, to: dest)
            }
            if isDir {
                let oldBaselinePrefix = oldRel + "/"
                let matchingBaseKeys = baselineSnapshots.keys.filter { $0 == oldRel || $0.hasPrefix(oldBaselinePrefix) }
                for k in matchingBaseKeys {
                    if let val = baselineSnapshots.removeValue(forKey: k) {
                        let suffix = String(k.dropFirst(oldRel.count))
                        baselineSnapshots[newRel + suffix] = val
                    }
                }
                if !matchingBaseKeys.isEmpty { saveBaselineMeta() }

                let matchingGhostKeys = deletedGhostContents.keys.filter { $0 == oldRel || $0.hasPrefix(oldBaselinePrefix) }
                for k in matchingGhostKeys {
                    if let val = deletedGhostContents.removeValue(forKey: k) {
                        let suffix = String(k.dropFirst(oldRel.count))
                        deletedGhostContents[newRel + suffix] = val
                    }
                }
                if !matchingGhostKeys.isEmpty { saveDeletedGhostsMeta() }

                let oldActiveID = activeTabID
                for idx in openTabs.indices {
                    let tPath = openTabs[idx].fileURL.standardizedFileURL.path
                    if tPath == oldStd || tPath.hasPrefix(oldPrefix) {
                        let tail = String(tPath.dropFirst(oldStd.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let newTabURL = tail.isEmpty ? dest : dest.appendingPathComponent(tail)
                        let oldTab = openTabs[idx]
                        var replacement = OpenTab(
                            fileURL: newTabURL,
                            content: oldTab.content,
                            languageOverride: oldTab.languageOverride,
                            isPinned: oldTab.isPinned
                        )
                        replacement.savedContent = oldTab.savedContent
                        replacement.selectedRangeLocation = oldTab.selectedRangeLocation
                        replacement.selectedRangeLength = oldTab.selectedRangeLength
                        openTabs[idx] = replacement
                        if oldActiveID == oldTab.id {
                            activeTabID = replacement.id
                        }
                    }
                }
                for idx in recentlyClosedTabs.indices {
                    let rPath = recentlyClosedTabs[idx].fileURL.standardizedFileURL.path
                    if rPath == oldStd || rPath.hasPrefix(oldPrefix) {
                        let tail = String(rPath.dropFirst(oldStd.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let newRecURL = tail.isEmpty ? dest : dest.appendingPathComponent(tail)
                        let oldRec = recentlyClosedTabs[idx]
                        recentlyClosedTabs[idx] = ClosedTabRecord(
                            fileURL: newRecURL,
                            content: oldRec.content,
                            languageOverride: oldRec.languageOverride,
                            isPinned: oldRec.isPinned,
                            selectedRangeLocation: oldRec.selectedRangeLocation
                        )
                    }
                }
            } else {
                if let baseVal = baselineSnapshots.removeValue(forKey: oldRel) {
                    baselineSnapshots[newRel] = baseVal
                    saveBaselineMeta()
                }
                if let ghostVal = deletedGhostContents.removeValue(forKey: oldRel) {
                    deletedGhostContents[newRel] = ghostVal
                    saveDeletedGhostsMeta()
                }
                if let entry = externalSingleFileURLs.removeValue(forKey: oldStd) {
                    externalSingleFileURLs[dest.standardizedFileURL.path] = entry
                }
                if let idx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == url.standardizedFileURL }) {
                    let oldTab = openTabs[idx]
                    let wasActive = (activeTabID == oldTab.id)
                    openTabs.remove(at: idx)
                    var updated = OpenTab(
                        fileURL: dest,
                        content: oldTab.content,
                        languageOverride: oldTab.languageOverride,
                        isPinned: oldTab.isPinned
                    )
                    updated.savedContent = oldTab.savedContent
                    updated.selectedRangeLocation = oldTab.selectedRangeLocation
                    updated.selectedRangeLength = oldTab.selectedRangeLength
                    openTabs.insert(updated, at: idx)
                    if wasActive { activeTabID = updated.id }
                }
                for idx in recentlyClosedTabs.indices where recentlyClosedTabs[idx].fileURL.standardizedFileURL == url.standardizedFileURL {
                    let oldRec = recentlyClosedTabs[idx]
                    recentlyClosedTabs[idx] = ClosedTabRecord(
                        fileURL: dest,
                        content: oldRec.content,
                        languageOverride: oldRec.languageOverride,
                        isPinned: oldRec.isPinned,
                        selectedRangeLocation: oldRec.selectedRangeLocation
                    )
                }
            }

            if let externalRoot = externalMirroredFolderURL, !oldRel.isEmpty, !newRel.isEmpty {
                let extSrc = externalRoot.appendingPathComponent(oldRel)
                let extDst = externalRoot.appendingPathComponent(newRel)
                if isCaseOnlyRename && FileManager.default.fileExists(atPath: extDst.path) {
                    let extTmp = extSrc.deletingLastPathComponent()
                        .appendingPathComponent(".3012_rename_\(UUID().uuidString)_\(trimmed)")
                    try? FileManager.default.moveItem(at: extSrc, to: extTmp)
                    try? FileManager.default.moveItem(at: extTmp, to: extDst)
                } else {
                    try? FileManager.default.moveItem(at: extSrc, to: extDst)
                }
            }

            reloadTree()
            onFileSavedOrChanged?()
            if !suppressOutboundSyncEvents,
               let insideOld = insideOldBeforeMove ?? (oldRel.isEmpty ? nil : oldRel),
               let insideNew = relativePathIfInsideRoot(dest) ?? (newRel.isEmpty ? nil : newRel) {
                onWorkspaceMutation?(.renameItem(oldRelativePath: insideOld, newRelativePath: insideNew, isDirectory: isDir))
            }
        } catch {
            return false
        }
        return true
    }

    private func stableShortHash(_ input: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for b in input.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return String(format: "%08llx", hash & 0xFFFF_FFFF)
    }

    public func switchWorkspaceFolder(to externalURL: URL, hasSecurityScope: Bool = false) {
        flushAutosaveSideEffects()
        lastFolderOpenError = nil
        lastFolderOpenSucceeded = false

        if externalURL.pathExtension.lowercased() == "zip" {
            importAndOpenZip(from: externalURL, hasSecurityScope: hasSecurityScope)
            return
        }

        // Persist any unsaved buffer edits before closing the current workspace
        saveAllTabs()

        let fm = FileManager.default
        let docsCanonical = canonicalPath(documentsDirectory)
        let targetCanonical = canonicalPath(externalURL)
        let rawFolderName = externalURL.lastPathComponent
        let safeFolderName = rawFolderName.isEmpty ? "ExternalProject" : rawFolderName
        // Anything inside the app's own container (Documents, the Linux home, a fresh clone) is opened in place.
        // Only folders from other apps / iCloud are copied, and that copy is hidden in Application Support
        // instead of a "_ExternalFolders" folder among the projects.
        let appDocuments = canonicalPath(fm.urls(for: .documentDirectory, in: .userDomainMask)[0])
        let insideApp = targetCanonical == appDocuments || targetCanonical.hasPrefix(appDocuments + "/")

        if insideApp || targetCanonical == docsCanonical || targetCanonical.hasPrefix(docsCanonical + "/") {
            // Already inside Documents/ container -> full direct R/W
            if hasSecurityScope {
                externalURL.stopAccessingSecurityScopedResource()
            }
            releaseActiveFolderSecurityScopes()
            releaseExternalSingleFileScopes()
            try? fm.createDirectory(at: externalURL, withIntermediateDirectories: true)
            self.rootURL = externalURL
            self.workspaceDisplayName = safeFolderName
            self.externalMirroredFolderURL = nil
            self.externalMirrorHasSecurityScope = false
            self.directScopedRootURL = nil
            self.directRootHasSecurityScope = false
        } else {
            // External folder picked from Files.app / iCloud Drive / Downloads:
            let acquiredScope = hasSecurityScope ? true : externalURL.startAccessingSecurityScopedResource()
            if let bookmark = try? externalURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(bookmark, forKey: "3012.lastExternalFolderBookmark")
            }

            let mirrorContainer = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("3012/external-mirrors", isDirectory: true)
            try? fm.createDirectory(at: mirrorContainer, withIntermediateDirectories: true)
            let localMirror = mirrorContainer.appendingPathComponent("\(safeFolderName)-\(stableShortHash(targetCanonical))", isDirectory: true)
            let mirrorResult = mirrorExternalDirectory(from: externalURL, to: localMirror)
            if mirrorResult.success {
                releaseActiveFolderSecurityScopes()
                releaseExternalSingleFileScopes()
                self.rootURL = localMirror
                self.workspaceDisplayName = safeFolderName
                self.externalMirroredFolderURL = externalURL
                self.externalMirrorHasSecurityScope = acquiredScope
                self.directScopedRootURL = nil
                self.directRootHasSecurityScope = false
            } else if (try? fm.contentsOfDirectory(at: externalURL, includingPropertiesForKeys: nil, options: [])) != nil {
                // Direct read works even without mirror
                releaseActiveFolderSecurityScopes()
                releaseExternalSingleFileScopes()
                self.rootURL = externalURL
                self.workspaceDisplayName = safeFolderName
                self.externalMirroredFolderURL = nil
                self.externalMirrorHasSecurityScope = false
                self.directScopedRootURL = externalURL
                self.directRootHasSecurityScope = acquiredScope
            } else {
                // iOS (.p12 sideload) denied folder FileProvider access — preserve active workspace and show banner!
                if acquiredScope {
                    externalURL.stopAccessingSecurityScopedResource()
                }
                let detail = mirrorResult.errorDetail ?? "Permission denied (Code=257)"
                let msg = L10n.tr(
                    "iOS (.p12 sideload) từ chối quyền mở trực tiếp thư mục \"\(safeFolderName)\" qua Files.app (\(detail)). Hãy dùng \"Chọn các File trong thư mục\" hoặc nhập file \".zip\" để mở 100% thành công.",
                    "iOS (.p12 sideload) blocked direct Files.app folder access for \"\(safeFolderName)\" (\(detail)). Use \"Pick Folder Files\" or import a .zip archive instead."
                )
                lastFolderOpenError = msg
                lastFolderOpenSucceeded = false
                statusBannerMessage = msg
                return
            }
        }

        self.openTabs.removeAll()
        self.recentlyClosedTabs.removeAll()
        self.activeTabID = nil
        rememberLastProject()
        refreshAvailableWorkspaces()
        loadCurrentWorkspaceAsync(openEntryFile: true)
        lastFolderOpenError = nil
        lastFolderOpenSucceeded = true
        statusBannerMessage = "Đã mở thư mục: \(self.workspaceDisplayName)"
        onFileSavedOrChanged?()
    }

    /// A project directly in the projects folder (/root/<name>) is reopened at the next launch.
    private func rememberLastProject() {
        let root = canonicalPath(rootURL)
        let projects = canonicalPath(documentsDirectory)
        if root.hasPrefix(projects + "/") {
            let rel = String(root.dropFirst(projects.count + 1))
            UserDefaults.standard.set(rel.components(separatedBy: "/").first ?? rel, forKey: Self.lastProjectKey)
        } else if root == projects {
            UserDefaults.standard.removeObject(forKey: Self.lastProjectKey)
        }
    }

    /// Alpine storage moved (projects folder changed): reopen the same project at its new place.
    public func relocateAfterStorageChange(oldProjects: URL) {
        let newProjects = documentsDirectory
        try? FileManager.default.createDirectory(at: newProjects, withIntermediateDirectories: true)
        var target = newProjects
        let current = canonicalPath(rootURL)
        let old = canonicalPath(oldProjects)
        if current.hasPrefix(old + "/") {
            let rel = String(current.dropFirst(old.count + 1))
            let candidate = newProjects.appendingPathComponent(rel, isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) { target = candidate }
        }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        switchWorkspaceFolder(to: target)
    }

    public func listInternalProjectFolders() -> [URL] {
        refreshAvailableWorkspaces()
        return availableWorkspaces
    }

    @discardableResult
    public func importCopiedItemsIntoProjectFolder(folderName rawName: String, resources: [PickedDocumentResource]) -> URL? {
        guard !resources.isEmpty else { return nil }
        if resources.count == 1, resources[0].url.pathExtension.lowercased() == "zip" {
            let ok = importAndOpenZip(from: resources[0].url, hasSecurityScope: resources[0].hasSecurityScope)
            return ok ? self.rootURL : nil
        }
        let clean = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        let baseName = clean.isEmpty ? "Imported_\(Int(Date().timeIntervalSince1970) % 10000)" : clean
        let target = documentsDirectory.appendingPathComponent(baseName, isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)

        var importedCount = 0
        for res in resources {
            defer {
                if res.hasSecurityScope {
                    res.url.stopAccessingSecurityScopedResource()
                }
            }
            let fileName = res.url.lastPathComponent
            guard !fileName.isEmpty, fileName != ".", fileName != ".." else { continue }
            let dst = target.appendingPathComponent(fileName)
            var fileData: Data? = try? Data(contentsOf: res.url)
            if fileData == nil {
                let coordinator = NSFileCoordinator(filePresenter: nil)
                var coordErr: NSError?
                coordinator.coordinate(readingItemAt: res.url, options: .withoutChanges, error: &coordErr) { coordURL in
                    fileData = try? Data(contentsOf: coordURL)
                }
            }
            if let data = fileData {
                try? data.write(to: dst, options: .atomic)
                importedCount += 1
            } else if (try? fm.copyItem(at: res.url, to: dst)) != nil {
                importedCount += 1
            }
        }

        guard importedCount > 0 else {
            let msg = L10n.tr(
                "Không thể đọc nội dung các file đã chọn.",
                "Could not read the selected files."
            )
            lastFolderOpenError = msg
            lastFolderOpenSucceeded = false
            statusBannerMessage = msg
            return nil
        }

        switchWorkspaceFolder(to: target, hasSecurityScope: false)
        statusBannerMessage = L10n.tr(
            "Đã nhập \(importedCount) file vào thư mục \(target.lastPathComponent)/",
            "Imported \(importedCount) file(s) into \(target.lastPathComponent)/"
        )
        return target
    }

    @discardableResult
    public func importAndOpenZip(from zipURL: URL, hasSecurityScope: Bool = false) -> Bool {
        flushAutosaveSideEffects()
        saveAllTabs()
        defer {
            if hasSecurityScope {
                zipURL.stopAccessingSecurityScopedResource()
            }
        }
        guard let importedDir = FileTimelineAndArchiveService.shared.importProjectZip(from: zipURL, into: documentsDirectory) else {
            let msg = FileTimelineAndArchiveService.shared.archiveStatusMessage
            lastFolderOpenError = msg
            lastFolderOpenSucceeded = false
            statusBannerMessage = msg
            return false
        }
        releaseActiveFolderSecurityScopes()
        releaseExternalSingleFileScopes()
        self.rootURL = importedDir
        self.workspaceDisplayName = importedDir.lastPathComponent
        self.openTabs.removeAll()
        self.recentlyClosedTabs.removeAll()
        self.activeTabID = nil
        rememberLastProject()
        refreshAvailableWorkspaces()
        loadCurrentWorkspaceAsync(openEntryFile: true)
        lastFolderOpenError = nil
        lastFolderOpenSucceeded = true
        statusBannerMessage = "Đã giải nén & mở dự án: \(importedDir.lastPathComponent)"
        onFileSavedOrChanged?()
        return true
    }

    public func extractZipAtURL(_ zipURL: URL) {
        if let extractedDir = FileTimelineAndArchiveService.shared.extractZipInPlace(from: zipURL) {
            reloadTree()
            let flatInExtracted = flattenFiles(in: buildNodes(at: extractedDir))
                .filter { !isArchiveOrBinaryExtension($0.pathExtension.lowercased()) }
            if let firstFile = flatInExtracted.first {
                openFile(at: firstFile)
            }
            statusBannerMessage = "Đã giải nén \(zipURL.lastPathComponent) -> \(extractedDir.lastPathComponent)/"
            onFileSavedOrChanged?()
        } else {
            statusBannerMessage = FileTimelineAndArchiveService.shared.archiveStatusMessage
        }
    }

    public func openExternalSingleFiles(from resources: [PickedDocumentResource]) {
        for resource in resources {
            openExternalSingleFile(
                from: resource.url,
                hasSecurityScope: resource.hasSecurityScope,
                isTemporaryCopy: resource.isTemporaryCopy
            )
        }
    }

    public func openExternalSingleFile(
        from externalURL: URL,
        hasSecurityScope: Bool = false,
        isTemporaryCopy: Bool = false
    ) {
        let actualScope = hasSecurityScope ? true : (!isTemporaryCopy && externalURL.startAccessingSecurityScopedResource())
        let ext = externalURL.pathExtension.lowercased()
        let isDir = (try? externalURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

        if ext == "zip" {
            importAndOpenZip(from: externalURL, hasSecurityScope: actualScope)
            return
        }
        if isDir {
            switchWorkspaceFolder(to: externalURL, hasSecurityScope: actualScope)
            return
        }

        let docsCanonical = canonicalPath(documentsDirectory)
        let inboxCanonical = canonicalPath(documentsDirectory.appendingPathComponent("Inbox", isDirectory: true))
        let targetCanonical = canonicalPath(externalURL)
        let isInboxURL = targetCanonical.hasPrefix(inboxCanonical + "/")
        if !isTemporaryCopy && !isInboxURL && targetCanonical.hasPrefix(docsCanonical + "/") {
            if actualScope { externalURL.stopAccessingSecurityScopedResource() }
            reloadTree()
            openFile(at: externalURL)
            statusBannerMessage = "Đã mở file: \(externalURL.lastPathComponent)"
            return
        }

        // External standalone file (or Inbox copy) from Files.app / iCloud Drive / Downloads:
        // Copy into active workspace so Live Server, 1-Tap Run, Terminal & AI Agent work immediately,
        // and retain security scope (when not temporary) so edits sync back to the original external file on save.
        let dest = rootURL.appendingPathComponent(externalURL.lastPathComponent)
        if canonicalPath(externalURL) == canonicalPath(dest) {
            if actualScope { externalURL.stopAccessingSecurityScopedResource() }
            reloadTree()
            openFile(at: dest)
            statusBannerMessage = "Đã mở file: \(dest.lastPathComponent)"
            onFileSavedOrChanged?()
            return
        }

        var fileData: Data? = try? Data(contentsOf: externalURL)
        if fileData == nil {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordErr: NSError?
            coordinator.coordinate(readingItemAt: externalURL, options: .withoutChanges, error: &coordErr) { coordURL in
                fileData = try? Data(contentsOf: coordURL)
            }
        }

        guard let data = fileData else {
            if actualScope { externalURL.stopAccessingSecurityScopedResource() }
            statusBannerMessage = "Không đọc được file: \(externalURL.lastPathComponent)"
            return
        }

        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        } catch {
            if actualScope { externalURL.stopAccessingSecurityScopedResource() }
            statusBannerMessage = "Không thể lưu bản sao file \(externalURL.lastPathComponent): \(error.localizedDescription)"
            return
        }

        if isInboxURL {
            try? FileManager.default.removeItem(at: externalURL)
        }

        if isTemporaryCopy || isInboxURL {
            if actualScope { externalURL.stopAccessingSecurityScopedResource() }
        } else {
            let destKey = dest.standardizedFileURL.path
            if let oldEntry = externalSingleFileURLs[destKey],
               oldEntry.hasScope,
               oldEntry.url.standardizedFileURL != externalURL.standardizedFileURL {
                oldEntry.url.stopAccessingSecurityScopedResource()
            }
            externalSingleFileURLs[destKey] = (url: externalURL, hasScope: actualScope)
        }

        reloadTree()
        if let existingIdx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == dest.standardizedFileURL }) {
            let refreshed = readTextWithEncodingFallback(from: dest) ?? openTabs[existingIdx].content
            openTabs[existingIdx].content = refreshed
            openTabs[existingIdx].savedContent = refreshed
            activeTabID = openTabs[existingIdx].id
        } else {
            openFile(at: dest)
        }
        statusBannerMessage = "Đã mở file lẻ: \(dest.lastPathComponent)"
        onFileSavedOrChanged?()
    }

    public func handleIncomingURL(_ url: URL) {
        openExternalSingleFile(from: url)
    }

    private func mirrorExternalDirectory(from externalURL: URL, to localMirror: URL) -> (success: Bool, errorDetail: String?) {
        let fm = FileManager.default
        let tempCopy = fm.temporaryDirectory.appendingPathComponent("mirror_\(UUID().uuidString)", isDirectory: true)

        func performDirectCopy(from sourceDir: URL) throws {
            let _ = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: [.isDirectoryKey], options: [])
            if fm.fileExists(atPath: tempCopy.path) {
                try? fm.removeItem(at: tempCopy)
            }
            try fm.createDirectory(at: tempCopy, withIntermediateDirectories: true)
            try copyDirectoryContentsRecursively(from: sourceDir, to: tempCopy)
            if fm.fileExists(atPath: localMirror.path) {
                try? fm.removeItem(at: localMirror)
            }
            try fm.createDirectory(at: localMirror.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: tempCopy, to: localMirror)
        }

        // 1. Direct filesystem traversal FIRST (avoids NSFileCoordinator Code=257 trap on .p12 sideloads)
        do {
            try performDirectCopy(from: externalURL)
            return (true, nil)
        } catch let directErr {
            try? fm.removeItem(at: tempCopy)
            // 2. Coordinated fallback for iCloud / FileProvider items that require downloading/coordination
            var success = false
            var coordError: NSError?
            var innerErrorDetail: String?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(readingItemAt: externalURL, options: .withoutChanges, error: &coordError) { coordinatedURL in
                do {
                    try performDirectCopy(from: coordinatedURL)
                    success = true
                } catch {
                    try? fm.removeItem(at: tempCopy)
                    innerErrorDetail = error.localizedDescription
                    success = false
                }
            }
            if success {
                return (true, nil)
            }
            let combinedErr = coordError?.localizedDescription ?? innerErrorDetail ?? directErr.localizedDescription
            return (false, combinedErr)
        }
    }

    private func copyDirectoryContentsRecursively(from srcDir: URL, to dstDir: URL) throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        for item in items {
            let name = item.lastPathComponent
            if name == ".DS_Store" || name == "__MACOSX" { continue }
            let dstItem = dstDir.appendingPathComponent(name)
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            if vals?.isSymbolicLink == true { continue }
            let isDir = vals?.isDirectory ?? false
            if vals?.isUbiquitousItem == true && vals?.ubiquitousItemDownloadingStatus != .current {
                try? fm.startDownloadingUbiquitousItem(at: item)
            }
            if isDir {
                try fm.createDirectory(at: dstItem, withIntermediateDirectories: true)
                try copyDirectoryContentsRecursively(from: item, to: dstItem)
            } else {
                // copyItem clones on APFS (same volume: no data is read or written) and streams otherwise; reading
                // each file into memory and writing it atomically (temp file + rename) is only the fallback.
                if fm.fileExists(atPath: dstItem.path) { try? fm.removeItem(at: dstItem) }
                if (try? fm.copyItem(at: item, to: dstItem)) == nil {
                    let data = try Data(contentsOf: item)
                    try data.write(to: dstItem, options: .atomic)
                }
            }
        }
    }

    private func syncFileChangeBackToExternalMirror(localFileURL: URL, content: String) {
        let localKey = localFileURL.standardizedFileURL.path
        if let linked = externalSingleFileURLs[localKey] {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordErr: NSError?
            var wrote = false
            coordinator.coordinate(writingItemAt: linked.url, options: .forReplacing, error: &coordErr) { coordinatedURL in
                if (try? content.write(to: coordinatedURL, atomically: true, encoding: .utf8)) != nil {
                    wrote = true
                }
            }
            if !wrote {
                try? content.write(to: linked.url, atomically: true, encoding: .utf8)
            }
        }
        guard let externalRoot = externalMirroredFolderURL,
              let rel = relativePathIfInsideRoot(localFileURL),
              !rel.isEmpty else { return }
        let extTarget = externalRoot.appendingPathComponent(rel)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordErr: NSError?
        coordinator.coordinate(writingItemAt: extTarget, options: .forReplacing, error: &coordErr) { coordinatedURL in
            try? FileManager.default.createDirectory(at: coordinatedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? content.write(to: coordinatedURL, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - VS Code Working-Tree Diff Baseline & Status Decoration Engine
    /// The app's private metadata folder of a project (git.json, baseline…), without creating anything.
    nonisolated public static func metaDirectoryLocation(for root: URL) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let canonical = canonicalPath(root)
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let safeKey = digest.map { String(format: "%02x", $0) }.joined()
        return appSupport
            .appendingPathComponent("3012WorkspaceMeta", isDirectory: true)
            .appendingPathComponent(safeKey, isDirectory: true)
    }

    /// A project folder moved (layout migration): its metadata follows it, so git remote / branch stay linked.
    nonisolated public static func moveMetadata(from old: URL, to new: URL) {
        let fm = FileManager.default
        let source = metaDirectoryLocation(for: old)
        let target = metaDirectoryLocation(for: new)
        guard source.path != target.path, fm.fileExists(atPath: source.path) else { return }
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] {
            let destination = target.appendingPathComponent(name)
            if !fm.fileExists(atPath: destination.path) {
                try? fm.moveItem(at: source.appendingPathComponent(name), to: destination)
            }
        }
        try? fm.removeItem(at: source)
    }

    nonisolated public static func metaDirectory(for root: URL) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = metaDirectoryLocation(for: root)
        if !FileManager.default.fileExists(atPath: dir.path) {
            // Migrate legacy suffix(64) base64 folder if present
            let rawLegacy = root.standardizedFileURL.path.data(using: .utf8)?
                .base64EncodedString()
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "") ?? ""
            let legacyKey = String(rawLegacy.suffix(64))
            if !legacyKey.isEmpty {
                let legacyDir = appSupport
                    .appendingPathComponent("3012WorkspaceMeta", isDirectory: true)
                    .appendingPathComponent(legacyKey, isDirectory: true)
                if FileManager.default.fileExists(atPath: legacyDir.path) {
                    try? FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? FileManager.default.copyItem(at: legacyDir, to: dir)
                }
            }
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func workspaceMetaDirectory(for root: URL) -> URL {
        Self.metaDirectory(for: root)
    }

    private var baselineMetaURL: URL {
        workspaceMetaDirectory(for: rootURL).appendingPathComponent("baseline.json")
    }

    private var deletedGhostsMetaURL: URL {
        workspaceMetaDirectory(for: rootURL).appendingPathComponent("deleted.json")
    }

    private func loadOrInitializeBaseline(at root: URL) {
        let meta = Self.loadOrSeedMeta(root: root)
        baselineSnapshots = meta.baseline
        deletedGhostContents = meta.ghosts
        baselinePartial = meta.partial
    }

    /// Makes the files as they are now the reference for the U/A/M/D marks. Without a given snapshot the folder is
    /// read on a background thread (a big project took seconds on the main thread) and the newest request wins.
    public func resetDiffBaselineToCurrentDisk(with customSnapshot: [String: String]? = nil) {
        deletedGhostContents.removeAll()
        saveDeletedGhostsMeta()
        baselineResetToken &+= 1
        if let customSnapshot {
            baselineSnapshots = customSnapshot
            baselinePartial = false
            saveBaselineMeta()
            reloadTree()
            return
        }
        guard !isShowingProjectsFolder else {
            baselineSnapshots = [:]
            reloadTree()
            return
        }
        let token = baselineResetToken
        let root = rootURL
        let metaDir = workspaceMetaDirectory(for: root)
        Task.detached(priority: .userInitiated) { [weak self] in
            let snap = Self.diskTextSnapshot(root: root, limitFiles: 6000, limitBytes: 48 * 1024 * 1024)
            if let data = try? JSONEncoder().encode(snap.files) {
                try? data.write(to: metaDir.appendingPathComponent("baseline.json"), options: .atomic)
            }
            let marker = metaDir.appendingPathComponent("baseline.partial")
            if snap.truncated { try? Data().write(to: marker) } else { try? FileManager.default.removeItem(at: marker) }
            await MainActor.run {
                guard let self, token == self.baselineResetToken, root == self.rootURL else { return }
                self.baselineSnapshots = snap.files
                self.baselinePartial = snap.truncated
                self.recomputeAllFileStatuses()
                self.refreshTreeFromDisk()
            }
        }
    }

    private func saveBaselineMeta() {
        if let data = try? JSONEncoder().encode(baselineSnapshots) {
            try? data.write(to: baselineMetaURL, options: .atomic)
        }
    }

    private func saveDeletedGhostsMeta() {
        if deletedGhostContents.isEmpty {
            try? FileManager.default.removeItem(at: deletedGhostsMetaURL)
        } else if let data = try? JSONEncoder().encode(deletedGhostContents) {
            try? data.write(to: deletedGhostsMetaURL, options: .atomic)
        }
    }

    private func snapshotCurrentDiskTextFiles(at root: URL) -> [String: String] {
        Self.diskTextSnapshot(root: root, limitFiles: 6000, limitBytes: 48 * 1024 * 1024).files
    }

    private func updateSingleFileStatus(for url: URL, liveContent: String) {
        let rel = relativePath(for: url)
        let status = WorkspaceFileDiffStatus.classify(
            baselineContent: baselineSnapshots[rel],
            currentContent: liveContent
        )
        if fileStatuses[rel] != status {
            if status == .unchanged {
                fileStatuses.removeValue(forKey: rel)
            } else {
                fileStatuses[rel] = status
            }
        }
    }

    /// Recomputes diff decorations on a background queue (reads files); the latest request wins.
    public func recomputeAllFileStatuses() {
        guard !isLoadingWorkspace, !isShowingProjectsFolder else { return }
        statusGeneration &+= 1
        let generation = statusGeneration
        let root = rootURL
        let baseline = baselineSnapshots
        let ghosts = deletedGhostContents
        let partial = baselinePartial
        var openContents: [String: String] = [:]
        for tab in openTabs {
            if let rel = relativePathIfInsideRoot(tab.fileURL) { openContents[rel] = tab.content }
        }
        Task.detached(priority: .utility) { [weak self] in
            let updated = Self.computeStatuses(root: root, baseline: baseline, ghosts: ghosts, partial: partial, openContents: openContents)
            await MainActor.run {
                guard let self, generation == self.statusGeneration else { return }
                if self.fileStatuses != updated { self.fileStatuses = updated }
            }
        }
    }

    public func diffStatus(for url: URL, isDeletedGhost: Bool = false) -> WorkspaceFileDiffStatus {
        if isDeletedGhost { return .deleted }
        let rel = relativePath(for: url)
        return fileStatuses[rel] ?? .unchanged
    }

    public func folderDiffStatus(for node: FileNode) -> WorkspaceFileDiffStatus {
        guard node.isDirectory, let children = node.children else { return .unchanged }
        var highest: WorkspaceFileDiffStatus = .unchanged
        for child in children {
            let childStatus = child.isDirectory ? folderDiffStatus(for: child) : diffStatus(for: child.url, isDeletedGhost: child.isDeletedGhost)
            if childStatus.priorityRank > highest.priorityRank {
                highest = childStatus
            }
        }
        return highest
    }

    public func performWorkspaceSearch(_ query: String, caseSensitive: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            return
        }
        var hits: [(url: URL, line: Int, preview: String)] = []
        for fileURL in flattenFiles(in: fileTree) {
            let stdURL = fileURL.standardizedFileURL
            let bufferContent = openTabs.first(where: { $0.fileURL.standardizedFileURL == stdURL })?.content
            guard let content = bufferContent ?? readTextWithEncodingFallback(from: fileURL) else { continue }
            let normalized = content
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let lines = normalized.components(separatedBy: "\n")
            for (idx, lineText) in lines.enumerated() {
                let matched = caseSensitive
                    ? lineText.contains(trimmed)
                    : lineText.localizedCaseInsensitiveContains(trimmed)
                if matched {
                    hits.append((fileURL, idx + 1, lineText.trimmingCharacters(in: .whitespaces)))
                    if hits.count >= 150 { break }
                }
            }
            if hits.count >= 150 { break }
        }
        searchResults = hits
    }

    @discardableResult
    public func performWorkspaceReplace(query: String, replacement: String, caseSensitive: Bool = false) -> (filesUpdated: Int, replacements: Int) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (0, 0) }
        var filesUpdated = 0
        var totalReplacements = 0
        let compareOpts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]

        for fileURL in flattenFiles(in: fileTree) {
            let ext = fileURL.pathExtension.lowercased()
            guard !isArchiveOrBinaryExtension(ext) else { continue }
            let stdURL = fileURL.standardizedFileURL
            let openIdx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == stdURL })
            guard let original = openIdx.map({ openTabs[$0].content }) ?? readTextWithEncodingFallback(from: fileURL) else { continue }

            var countInFile = 0
            var searchStart = original.startIndex
            while let foundRange = original.range(of: trimmed, options: compareOpts, range: searchStart..<original.endIndex) {
                countInFile += 1
                searchStart = foundRange.upperBound
            }
            guard countInFile > 0 else { continue }

            let updatedText = original.replacingOccurrences(of: trimmed, with: replacement, options: compareOpts)
            FileTimelineAndArchiveService.shared.recordSnapshot(for: fileURL, content: original, label: "Find & Replace")
            try? updatedText.write(to: fileURL, atomically: true, encoding: .utf8)
            syncFileChangeBackToExternalMirror(localFileURL: fileURL, content: updatedText)

            if let openIdx {
                openTabs[openIdx].content = updatedText
                openTabs[openIdx].savedContent = updatedText
                onAnyTabSavedWithURL?(fileURL, updatedText)
            }

            let rel = relativePath(for: fileURL)
            if !suppressOutboundSyncEvents && !rel.isEmpty {
                onWorkspaceMutation?(.upsertFile(relativePath: rel, content: updatedText))
            }
            filesUpdated += 1
            totalReplacements += countInFile
        }

        if filesUpdated > 0 {
            recomputeAllFileStatuses()
            onFileSavedOrChanged?()
            performWorkspaceSearch(query, caseSensitive: caseSensitive)
            statusBannerMessage = "Đã thay thế \(totalReplacements) vị trí trong \(filesUpdated) file."
        }
        return (filesUpdated, totalReplacements)
    }

    // MARK: - Two-Way PC Sync Inbound Operations (Zero Echo)
    nonisolated public static func isSafeRelativeSyncPath(_ rel: String) -> Bool {
        let trimmed = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !trimmed.isEmpty else { return false }
        let parts = trimmed.split(separator: "/").map(String.init)
        return !parts.contains("..") && !parts.contains(".") && !trimmed.contains("\\")
    }

    private func isSafeRelativeSyncPath(_ rel: String) -> Bool {
        Self.isSafeRelativeSyncPath(rel)
    }

    public func collectAllSyncableTextFiles(maxFileBytes: Int = 512_000) -> [String: String] {
        var result = snapshotCurrentDiskTextFiles(at: rootURL)
        for tab in openTabs {
            let rel = relativePath(for: tab.fileURL)
            guard !rel.isEmpty, !isArchiveOrBinaryExtension(tab.fileURL.pathExtension.lowercased()) else { continue }
            if tab.content.utf8.count < maxFileBytes {
                result[rel] = tab.content
            }
        }
        return result
    }

    public func applyRemoteUpsert(relativePath rel: String, content: String, recordConflictTimeline: Bool = true) {
        guard isSafeRelativeSyncPath(rel) else { return }
        let targetURL = rootURL.appendingPathComponent(rel)
        let prevSuppression = suppressOutboundSyncEvents
        suppressOutboundSyncEvents = true
        defer { suppressOutboundSyncEvents = prevSuppression }

        if recordConflictTimeline {
            if let openIdx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL }),
               openTabs[openIdx].isDirty,
               openTabs[openIdx].content != content {
                FileTimelineAndArchiveService.shared.recordSnapshot(for: targetURL, content: openTabs[openIdx].content, label: "PC Sync Conflict Backup")
            } else if let diskPrev = readTextWithEncodingFallback(from: targetURL), diskPrev != content {
                FileTimelineAndArchiveService.shared.recordSnapshot(for: targetURL, content: diskPrev, label: "PC Sync Before")
            }
        }

        try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? content.write(to: targetURL, atomically: true, encoding: .utf8)
        syncFileChangeBackToExternalMirror(localFileURL: targetURL, content: content)
        deletedGhostContents.removeValue(forKey: rel)

        if let idx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL }) {
            let clampedLoc = min(openTabs[idx].selectedRangeLocation, (content as NSString).length)
            openTabs[idx].content = content
            openTabs[idx].savedContent = content
            openTabs[idx].selectedRangeLocation = clampedLoc
            openTabs[idx].selectedRangeLength = 0
        }

        reloadTree()
        onFileSavedOrChanged?()
    }

    public func applyRemoteDelete(relativePath rel: String) {
        guard isSafeRelativeSyncPath(rel) else { return }
        let targetURL = rootURL.appendingPathComponent(rel)
        guard FileManager.default.fileExists(atPath: targetURL.path) else { return }
        let prevSuppression = suppressOutboundSyncEvents
        suppressOutboundSyncEvents = true
        defer { suppressOutboundSyncEvents = prevSuppression }
        deleteItem(at: targetURL)
    }

    public func applyRemoteRename(oldRelativePath: String, newRelativePath: String) {
        guard isSafeRelativeSyncPath(oldRelativePath), isSafeRelativeSyncPath(newRelativePath) else { return }
        let srcURL = rootURL.appendingPathComponent(oldRelativePath)
        let dstURL = rootURL.appendingPathComponent(newRelativePath)
        guard FileManager.default.fileExists(atPath: srcURL.path) else { return }
        let prevSuppression = suppressOutboundSyncEvents
        suppressOutboundSyncEvents = true
        defer { suppressOutboundSyncEvents = prevSuppression }

        try? FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if srcURL.deletingLastPathComponent().standardizedFileURL == dstURL.deletingLastPathComponent().standardizedFileURL {
            renameItem(at: srcURL, to: dstURL.lastPathComponent)
        } else {
            let isDir = (try? srcURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let oldStd = srcURL.standardizedFileURL.path
            let oldPrefix = oldStd + "/"
            do {
                let dstCanon = Self.canonicalPath(dstURL)
                if Self.canonicalPath(srcURL) != dstCanon && FileManager.default.fileExists(atPath: dstURL.path) {
                    try FileManager.default.removeItem(at: dstURL)
                }
                try FileManager.default.moveItem(at: srcURL, to: dstURL)
                if isDir {
                    let oldBasePrefix = oldRelativePath + "/"
                    let baseKeys = baselineSnapshots.keys.filter { $0 == oldRelativePath || $0.hasPrefix(oldBasePrefix) }
                    for k in baseKeys {
                        if let val = baselineSnapshots.removeValue(forKey: k) {
                            let suffix = String(k.dropFirst(oldRelativePath.count))
                            baselineSnapshots[newRelativePath + suffix] = val
                        }
                    }
                    if !baseKeys.isEmpty { saveBaselineMeta() }

                    let ghostKeys = deletedGhostContents.keys.filter { $0 == oldRelativePath || $0.hasPrefix(oldBasePrefix) }
                    for k in ghostKeys {
                        if let val = deletedGhostContents.removeValue(forKey: k) {
                            let suffix = String(k.dropFirst(oldRelativePath.count))
                            deletedGhostContents[newRelativePath + suffix] = val
                        }
                    }
                    if !ghostKeys.isEmpty { saveDeletedGhostsMeta() }

                    for idx in openTabs.indices {
                        let tPath = openTabs[idx].fileURL.standardizedFileURL.path
                        if tPath == oldStd || tPath.hasPrefix(oldPrefix) {
                            let tail = String(tPath.dropFirst(oldStd.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            let newTabURL = tail.isEmpty ? dstURL : dstURL.appendingPathComponent(tail)
                            let oldTab = openTabs[idx]
                            var updated = OpenTab(
                                fileURL: newTabURL,
                                content: oldTab.content,
                                languageOverride: oldTab.languageOverride,
                                isPinned: oldTab.isPinned
                            )
                            updated.savedContent = oldTab.savedContent
                            updated.selectedRangeLocation = oldTab.selectedRangeLocation
                            updated.selectedRangeLength = oldTab.selectedRangeLength
                            openTabs[idx] = updated
                            if activeTabID == oldTab.id { activeTabID = updated.id }
                        }
                    }
                    for idx in recentlyClosedTabs.indices {
                        let rPath = recentlyClosedTabs[idx].fileURL.standardizedFileURL.path
                        if rPath == oldStd || rPath.hasPrefix(oldPrefix) {
                            let tail = String(rPath.dropFirst(oldStd.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                            let newRecURL = tail.isEmpty ? dstURL : dstURL.appendingPathComponent(tail)
                            let oldRec = recentlyClosedTabs[idx]
                            recentlyClosedTabs[idx] = ClosedTabRecord(
                                fileURL: newRecURL,
                                content: oldRec.content,
                                languageOverride: oldRec.languageOverride,
                                isPinned: oldRec.isPinned,
                                selectedRangeLocation: oldRec.selectedRangeLocation
                            )
                        }
                    }
                } else {
                    if let baseVal = baselineSnapshots.removeValue(forKey: oldRelativePath) {
                        baselineSnapshots[newRelativePath] = baseVal
                        saveBaselineMeta()
                    }
                    if let ghostVal = deletedGhostContents.removeValue(forKey: oldRelativePath) {
                        deletedGhostContents[newRelativePath] = ghostVal
                        saveDeletedGhostsMeta()
                    }
                    if let entry = externalSingleFileURLs.removeValue(forKey: oldStd) {
                        externalSingleFileURLs[dstURL.standardizedFileURL.path] = entry
                    }
                    if let oldIdx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == srcURL.standardizedFileURL }) {
                        let oldTab = openTabs[oldIdx]
                        var updated = OpenTab(
                            fileURL: dstURL,
                            content: oldTab.content,
                            languageOverride: oldTab.languageOverride,
                            isPinned: oldTab.isPinned
                        )
                        updated.savedContent = oldTab.savedContent
                        updated.selectedRangeLocation = oldTab.selectedRangeLocation
                        updated.selectedRangeLength = oldTab.selectedRangeLength
                        openTabs[oldIdx] = updated
                        if activeTabID == oldTab.id { activeTabID = updated.id }
                    }
                    for idx in recentlyClosedTabs.indices where recentlyClosedTabs[idx].fileURL.standardizedFileURL == srcURL.standardizedFileURL {
                        let oldRec = recentlyClosedTabs[idx]
                        recentlyClosedTabs[idx] = ClosedTabRecord(
                            fileURL: dstURL,
                            content: oldRec.content,
                            languageOverride: oldRec.languageOverride,
                            isPinned: oldRec.isPinned,
                            selectedRangeLocation: oldRec.selectedRangeLocation
                        )
                    }
                }
                if let externalRoot = externalMirroredFolderURL {
                    let extSrc = externalRoot.appendingPathComponent(oldRelativePath)
                    let extDst = externalRoot.appendingPathComponent(newRelativePath)
                    try? FileManager.default.createDirectory(at: extDst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? FileManager.default.moveItem(at: extSrc, to: extDst)
                }
                reloadTree()
                onFileSavedOrChanged?()
            } catch {}
        }
    }

    public func applyRemoteCreateDirectory(relativePath rel: String) {
        guard isSafeRelativeSyncPath(rel) else { return }
        let dirURL = rootURL.appendingPathComponent(rel, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        reloadTree()
    }

    public func applyRemoteFullSnapshot(_ files: [String: String]) {
        let prevSuppression = suppressOutboundSyncEvents
        suppressOutboundSyncEvents = true
        defer { suppressOutboundSyncEvents = prevSuppression }

        for (rel, content) in files {
            guard isSafeRelativeSyncPath(rel) else { continue }
            let targetURL = rootURL.appendingPathComponent(rel)
            if let existing = openTabs.first(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL })?.content
                ?? readTextWithEncodingFallback(from: targetURL),
               existing != content {
                FileTimelineAndArchiveService.shared.recordSnapshot(for: targetURL, content: existing, label: "PC Sync Pull")
            }
            try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? content.write(to: targetURL, atomically: true, encoding: .utf8)
            syncFileChangeBackToExternalMirror(localFileURL: targetURL, content: content)
            if let idx = openTabs.firstIndex(where: { $0.fileURL.standardizedFileURL == targetURL.standardizedFileURL }) {
                let clampedLoc = min(openTabs[idx].selectedRangeLocation, (content as NSString).length)
                openTabs[idx].content = content
                openTabs[idx].savedContent = content
                openTabs[idx].selectedRangeLocation = clampedLoc
                openTabs[idx].selectedRangeLength = 0
            }
        }
        reloadTree()
        onFileSavedOrChanged?()
    }

    // MARK: - 1-Tap Project Starter Templates
    @discardableResult
    public func scaffoldStarterTemplate(kind: ProjectStarterKind) -> URL {
        saveAllTabs()
        let folderName = "\(kind.folderPrefix)_\(Int(Date().timeIntervalSince1970) % 10000)"
        let target = documentsDirectory.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let files: [String: String]
        switch kind {
        case .modernWebLanding:
            files = [
                "index.html": """
                <!DOCTYPE html>
                <html lang="vi">
                <head>
                  <meta charset="UTF-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
                  <title>\(folderName) - Cityiscoding Live Web</title>
                  <link rel="stylesheet" href="styles.css" />
                </head>
                <body>
                  <main class="card">
                    <span class="tag">LIVE :5500</span>
                    <h1>\(folderName)</h1>
                    <p>Chỉnh sửa HTML/CSS/JS trong Cityiscoding Mobile IDE và chia sẻ link ngay lập tức.</p>
                    <button id="actionBtn">Bấm thử tương tác</button>
                    <p id="statusText" class="muted"></p>
                  </main>
                  <script src="app.js"></script>
                </body>
                </html>
                """,
                "styles.css": """
                :root { color-scheme: dark; }
                * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
                body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: #0f172a; color: #f8fafc; padding: 20px; }
                .card { max-width: 440px; width: 100%; background: #1e293b; border: 1px solid #334155; border-radius: 16px; padding: 24px; }
                .tag { display: inline-block; font-size: 11px; font-weight: 700; padding: 4px 10px; border-radius: 999px; background: #0284c7; color: #fff; }
                button { width: 100%; padding: 12px; border: 0; border-radius: 10px; background: #10b981; color: #052e16; font-weight: 700; font-size: 15px; cursor: pointer; }
                .muted { color: #94a3b8; font-size: 13px; min-height: 18px; }
                """,
                "app.js": """
                let clicks = 0;
                const btn = document.getElementById("actionBtn");
                const statusText = document.getElementById("statusText");
                if (btn && statusText) {
                  btn.addEventListener("click", () => {
                    clicks += 1;
                    statusText.textContent = `Đã tương tác ${clicks} lần lúc ${new Date().toLocaleTimeString()}`;
                    console.log("Interactive click:", clicks);
                  });
                }
                """
            ]
        case .cppCompetitive:
            files = [
                "main.cpp": """
                #include <bits/stdc++.h>
                using namespace std;

                int main() {
                    ios::sync_with_stdio(false);
                    cin.tie(nullptr);

                    int n;
                    if (!(cin >> n)) return 0;
                    vector<long long> a(n);
                    for (int i = 0; i < n; ++i) cin >> a[i];
                    sort(a.begin(), a.end());
                    for (int i = 0; i < n; ++i) {
                        if (i) cout << ' ';
                        cout << a[i];
                    }
                    cout << '\\n';
                    return 0;
                }
                """,
                "input.txt": "5\n42 7 19 88 3\n",
                "README.md": "# C++20 Competitive Programming\n\n- Bấm **Run** để chạy nhanh ~1-2s qua Smart Execution Router.\n- Dùng **Developer Tools -> CP Multi-Test Judge** để chấm nhiều test case tự động.\n"
            ]
        case .pythonAutomation:
            files = [
                "main.py": """
                import json
                from datetime import datetime

                def build_summary(items):
                    return {
                        "total": len(items),
                        "sum": sum(items),
                        "avg": round(sum(items) / max(1, len(items)), 2),
                        "timestamp": datetime.utcnow().isoformat() + "Z",
                    }

                if __name__ == "__main__":
                    sample = [12, 25, 38, 44, 51]
                    print(json.dumps(build_summary(sample), ensure_ascii=False, indent=2))
                """,
                "requirements.txt": "requests>=2.31.0\n",
                "README.md": "# Python Automation Starter\n\nChạy Python 3.12 ổn định trong 1 chạm không lỗi PID 1.\n"
            ]
        case .markdownDocs:
            files = [
                "README.md": """
                # Tài Liệu Hệ Thống & Sơ Đồ Mermaid

                ## Luồng Đồng Bộ 2 Chiều PC <-> Mobile
                ```mermaid
                sequenceDiagram
                    participant PC as VS Code / PC Folder
                    participant Relay as cityiscoding-pc-sync (Wi-Fi / 4G)
                    participant App as Cityiscoding iOS IDE
                    PC->>Relay: Save file (fs.watch)
                    Relay->>App: WebSocket JSON upsert
                    App-->>PC: Auto-Save Patch (2-Way)
                ```
                """,
                "NOTES.md": "# Ghi chú nhanh\n\n- Bấm nút Preview khi đang mở `.md` để render đầy đủ Markdown & Mermaid.\n"
            ]
        }

        for (rel, body) in files {
            let fileURL = target.appendingPathComponent(rel)
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? body.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        switchWorkspaceFolder(to: target)
        return target
    }

    public func reloadOpenTabsFromDisk() {
        let fm = FileManager.default
        var removedIDs: [URL] = []
        for i in openTabs.indices {
            let url = openTabs[i].fileURL
            if !fm.fileExists(atPath: url.path) {
                if !openTabs[i].isDirty {
                    removedIDs.append(openTabs[i].id)
                }
                continue
            }
            guard !openTabs[i].isDirty,
                  let text = readTextWithEncodingFallback(from: url) else { continue }
            let clampedLoc = min(openTabs[i].selectedRangeLocation, (text as NSString).length)
            openTabs[i].content = text
            openTabs[i].savedContent = text
            openTabs[i].selectedRangeLocation = clampedLoc
            openTabs[i].selectedRangeLength = 0
        }
        if !removedIDs.isEmpty {
            let removedSet = Set(removedIDs)
            openTabs.removeAll { removedSet.contains($0.id) }
            if let active = activeTabID, removedSet.contains(active) {
                activeTabID = openTabs.first?.id
            }
        }
        recomputeAllFileStatuses()
    }

    public func clearDeletedGhostEntry(relativePath: String) {
        if deletedGhostContents.removeValue(forKey: relativePath) != nil {
            saveDeletedGhostsMeta()
            recomputeAllFileStatuses()
        }
    }
}
