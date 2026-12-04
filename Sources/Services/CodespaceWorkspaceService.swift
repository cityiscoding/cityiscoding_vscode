import Foundation
import UIKit

extension Notification.Name {
    /// userInfo "codespace": a codespace name. The app opens that codespace's project in the Explorer.
    static let cityiscodingOpenCodespaceProject = Notification.Name("cityiscoding.openCodespaceProject")
    /// userInfo "terminal": a terminal tab's UUID. The app shows that tab.
    static let cityiscodingShowTerminal = Notification.Name("cityiscoding.showTerminal")
}

/// A codespace's project on the iPhone. Its files are copied to Documents/_Codespaces/<codespace>/<repository> (the VM
/// sees it as /documents/_Codespaces/...), and the Explorer and editor use that copy like any project:
/// - saves, new folders, renames and deletions go to the codespace at once;
/// - the codespace's own changes (its terminal, git pull, another editor) come back on each check: on Reload, when
///   the app returns, and every 20 s (slowing to 5 min while nothing changes) while the Explorer shows the project.
///   An unchanged codespace answers with one short line (a hash of its file list).
/// A file changed on both sides is kept as it is on the iPhone and listed, never overwritten. Nothing is sent to a
/// codespace that is not running (gh would start it, and GitHub bills running time): edits wait until it runs again.
/// The copy and the codespace talk through `cityiscoding-cs exec` in the VM (see `CodespaceScripts`).
@MainActor
public final class CodespaceWorkspaceService: ObservableObject {
    public static let shared = CodespaceWorkspaceService()

    public struct Project: Codable, Equatable {
        public var name: String
        public var displayName: String
        public var repository: String
        /// The project folder in the codespace (absolute).
        public var remoteRoot: String
        /// The copy, relative to Documents.
        public var localPath: String
    }

    public enum Phase: Equatable {
        case idle
        case working(String)
        case failed(String)
        /// The codespace is not running or was deleted: the copy stays usable, nothing is sent.
        case paused(String)
    }

    /// The codespace project open in the Explorer now.
    @Published public private(set) var active: Project?
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var lastSync: Date?
    /// Files changed both on the iPhone and in the codespace since the last copy.
    @Published public private(set) var conflicts: [String] = []
    /// Remarks of the last check (a list cut at `CodespaceScripts.maxEntries`).
    @Published public private(set) var note = ""
    /// The codespace whose project is being prepared (its progress is `phase`).
    @Published public private(set) var opening: String?
    /// Why the last preparation failed (shown until the next one).
    @Published public var openFailure: String?

    private weak var workspace: WorkspaceManager?
    private var bindings: [Project] = []
    private var manifests: [String: CodespaceManifest] = [:]
    /// Saves waiting to be sent (one send per file however often it was saved meanwhile).
    private var pendingUpserts: Set<String> = []
    private var chain: Task<Void, Never>?
    private var lastCheck = Date.distantPast
    private var runningConfirmed = Date.distantPast
    private var runningConfirmedFor: String?
    /// The user's last action on the project: periodic checks stop 30 minutes after it, so a screen left open does
    /// not keep the codespace awake.
    private var lastUse = Date()
    /// Seconds between periodic checks: 20, doubling up to 300 while nothing changes.
    public private(set) var interval: TimeInterval = 20

    private init() {
        bindings = Self.loadBindings()
    }

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("codespace-files", text, level: level)
    }

    // MARK: - Storage

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    /// Documents/_Codespaces: one folder per codespace.
    static var container: URL { documents.appendingPathComponent("_Codespaces", isDirectory: true) }
    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012/codespaces", isDirectory: true)
    }
    private static var bindingsURL: URL { store.appendingPathComponent("bindings.json") }

    private static func loadBindings() -> [Project] {
        guard let data = try? Data(contentsOf: bindingsURL) else { return [] }
        return (try? JSONDecoder().decode([Project].self, from: data)) ?? []
    }

    private func saveBindings() {
        try? FileManager.default.createDirectory(at: Self.store, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(bindings) { try? data.write(to: Self.bindingsURL, options: .atomic) }
    }

    private func manifest(_ name: String) -> CodespaceManifest {
        if let cached = manifests[name] { return cached }
        let url = Self.store.appendingPathComponent(name + ".json")
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(CodespaceManifest.self, from: $0) }
        manifests[name] = loaded ?? CodespaceManifest()
        return manifests[name] ?? CodespaceManifest()
    }

    private func save(_ manifest: CodespaceManifest, for name: String) {
        manifests[name] = manifest
        try? FileManager.default.createDirectory(at: Self.store, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(manifest) {
            try? data.write(to: Self.store.appendingPathComponent(name + ".json"), options: .atomic)
        }
    }

    func localURL(_ binding: Project) -> URL {
        Self.documents.appendingPathComponent(binding.localPath, isDirectory: true)
    }

    nonisolated private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func remote(_ binding: Project, _ relative: String) -> String {
        binding.remoteRoot + "/" + relative
    }

    // MARK: - Workspace

    /// Called once at launch with the app's workspace; the project open now may be a codespace's.
    public func attach(_ workspace: WorkspaceManager) {
        self.workspace = workspace
        workspaceRootChanged(workspace.rootURL)
    }

    /// The Explorer opened another folder: it is a codespace's project when it is one of the copies.
    public func workspaceRootChanged(_ root: URL) {
        let path = Self.canonical(root)
        let found = bindings.first { Self.canonical(localURL($0)) == path }
        guard found != active else { return }
        active = found
        conflicts = []
        note = ""
        phase = .idle
        guard found != nil else { return }
        log("project opened")
        touch()
        requestSync(force: false)
        CodespacesService.shared.watchInUse()
    }

    /// Opening the project or pressing Reload: checks start again at the short interval.
    public func touch() {
        lastUse = Date()
        interval = 20
    }

    // MARK: - Opening a codespace's project

    /// Makes (or refreshes) the iPhone copy of `codespace`'s project, starting the codespace when it is stopped, and
    /// returns its folder to be opened as the workspace. nil on failure (`phase` says why).
    public func prepareProject(_ codespace: GitHubCodespace) async -> URL? {
        let service = CodespacesService.shared
        let name = codespace.name
        guard GitHubCodespace.isSafeName(name), opening == nil else { return nil }
        opening = name
        openFailure = nil
        defer {
            opening = nil
            if case .failed(let reason) = phase, active?.name != name { openFailure = reason }
        }
        touch()
        if !codespace.isRunning {
            phase = .working("Đang bật codespace…")
            guard await service.start(codespace) else {
                phase = .failed(service.rowError[name] ?? "Không bật được codespace.")
                return nil
            }
        }
        runningConfirmed = Date()
        runningConfirmedFor = name
        let repositoryName = codespace.repository.split(separator: "/").last.map(String.init) ?? ""
        let report: (String) -> Void = { [weak self] step in self?.phase = .working(step) }
        phase = .working("Đang tìm thư mục dự án trong codespace…")
        let found = await service.exec(name, CodespaceScripts.remote(CodespaceScripts.rootScript, [repositoryName]),
                                       timeout: 240, report: report)
        let line = found.output.split(whereSeparator: \.isNewline).first { $0.hasPrefix("ROOT /") }
        guard let line else {
            let detail = found.code == -1 && !found.output.isEmpty ? found.output : "Không tìm thấy thư mục dự án trong codespace (/workspaces/…)."
            phase = .failed(detail)
            log("open: no project folder (exit \(found.code))", level: "warning")
            return nil
        }
        let folder = Self.folderName(repositoryName.isEmpty ? name : repositoryName)
        let binding = Project(name: name, displayName: codespace.displayName, repository: codespace.repository,
                              remoteRoot: String(line.dropFirst(5)), localPath: "_Codespaces/\(name)/\(folder)")
        bindings.removeAll { $0.name == name }
        bindings.append(binding)
        saveBindings()
        try? FileManager.default.createDirectory(at: localURL(binding), withIntermediateDirectories: true)
        phase = .working("Đang tải dự án về iPhone…")
        let copied = await serial { await self.syncOnce(binding, force: true) }
        if !copied, manifest(name).files.isEmpty {
            if case .working = phase { phase = .failed("Không tải được dự án từ codespace.") }
            return nil
        }
        return localURL(binding)
    }

    private static func folderName(_ text: String) -> String {
        let cleaned = text.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "-" }
        let name = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return name.isEmpty ? "project" : String(name.prefix(80))
    }

    // MARK: - Checks

    /// Runs `operation` after everything queued before it: copies and sends never overlap.
    private func serial(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = chain
        let task = Task { @MainActor () -> Bool in
            await previous?.value
            return await operation()
        }
        chain = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    /// A check soon (Reload, back in the app, the project just opened). `force` lists every file again.
    public func requestSync(force: Bool) {
        guard let binding = active else { return }
        Task { _ = await serial { await self.syncOnce(binding, force: force) } }
    }

    /// Reload in the Explorer.
    public func syncNow() {
        touch()
        requestSync(force: true)
    }

    /// Back in the app.
    public func appBecameActive() {
        guard active != nil else { return }
        requestSync(force: false)
    }

    /// The Explorer's periodic check: only in the foreground, at the current interval, and for 30 minutes after the
    /// user's last action on the project.
    public func syncIfDue() async {
        guard let binding = active, UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(lastUse) < 30 * 60,
              Date().timeIntervalSince(lastCheck) >= interval else { return }
        if case .working = phase { return }
        _ = await serial { await self.syncOnce(binding, force: false) }
    }

    /// The codespace runs (asked at most once a minute). Nothing is sent to a stopped one: gh would start it.
    private func reachable(_ binding: Project) async -> Bool {
        if runningConfirmedFor == binding.name, Date().timeIntervalSince(runningConfirmed) < 60 { return true }
        switch await CodespacesService.shared.presence(of: binding.name) {
        case .running:
            runningConfirmed = Date()
            runningConfirmedFor = binding.name
            if active == binding, case .paused = phase { phase = .idle }
            return true
        case .notRunning(let state):
            if active == binding {
                phase = .paused("Codespace \(state.lowercased()): vẫn sửa được trên iPhone, thay đổi sẽ gửi khi codespace chạy lại.")
            }
        case .gone:
            codespaceWentAway(binding.name, deleted: true)
        case .unknown:
            if active == binding { phase = .failed("Không kết nối được GitHub: sẽ thử lại.") }
        }
        // Asking GitHub again is spaced out too (once a minute at first, then every five).
        lastCheck = Date()
        interval = min(max(interval, 60) * 2, 300)
        return false
    }

    /// Called by `CodespacesService` when the codespace stopped or was deleted.
    public func codespaceWentAway(_ name: String, deleted: Bool) {
        if runningConfirmedFor == name { runningConfirmedFor = nil }
        guard active?.name == name else { return }
        phase = .paused(deleted
                        ? "Codespace đã bị xoá: bản trên iPhone chỉ còn là bản sao."
                        : "Codespace đã dừng: vẫn sửa được trên iPhone, thay đổi sẽ gửi khi bật lại.")
    }

    private func exec(_ binding: Project, _ script: String, _ arguments: [String], stdin: String? = nil,
                      pipeTo: String? = nil, timeout: TimeInterval = 120) async -> (code: Int32, output: String) {
        await CodespacesService.shared.exec(binding.name, CodespaceScripts.remote(script, arguments), stdin: stdin,
                                            pipeTo: pipeTo, timeout: timeout, report: { [weak self] step in
            if self?.active == binding { self?.phase = .working(step) }
        })
    }

    /// One check: deletions made while the codespace was away, the codespace's file list, then whatever the two sides
    /// need (see `CodespaceSyncPlan`). Returns false when something could not be done (it is tried again next time).
    private func syncOnce(_ binding: Project, force: Bool) async -> Bool {
        guard await reachable(binding) else { return false }
        var current = manifest(binding.name)
        defer { save(current, for: binding.name) }
        let isActive = active == binding
        for path in current.localDeletes.sorted() {
            let result = await exec(binding, CodespaceScripts.deleteScript, [remote(binding, path)])
            guard result.code == 0 else { return failed(binding, "Chưa xoá được \(path) trong codespace: sẽ thử lại.") }
            current.localDeletes.remove(path)
        }
        let previous = force || current.files.isEmpty ? "" : current.hash
        let listed = await exec(binding, CodespaceScripts.listScript,
                                [binding.remoteRoot, previous, String(CodespaceScripts.maxEntries)], timeout: 240)
        lastCheck = Date()
        guard let listing = CodespaceListing.parse(listed.output) else {
            let reason = listed.output.contains("NOROOT")
                ? "Thư mục dự án không còn trong codespace (\(binding.remoteRoot))."
                : "Không đọc được danh sách file của codespace (mã \(listed.code))."
            log("list failed (exit \(listed.code))", level: "warning")
            return failed(binding, reason)
        }
        if listing.unchanged {
            finish(binding, changed: false)
            return true
        }
        let root = localURL(binding)
        let scanned = Self.scan(root)
        let plan = CodespaceSyncPlan.make(listing: listing, manifest: current, local: scanned.files, localDirs: scanned.dirs)
        let fm = FileManager.default
        var ok = true
        var changedHere = false
        for dir in plan.makeDirs {
            try? fm.createDirectory(at: root.appendingPathComponent(dir, isDirectory: true), withIntermediateDirectories: true)
            changedHere = true
        }
        // A file edited on the iPhone since the plan was made is not overwritten (it is sent next time instead).
        let fetch = plan.fetch.filter { path in
            guard let entry = current.files[path], let now = Self.stat(root.appendingPathComponent(path)) else { return true }
            return now.size == entry.localSize && abs(now.time - entry.localTime) < 0.01
        }
        if !fetch.isEmpty {
            if isActive { phase = .working("Đang tải \(fetch.count) file từ codespace…") }
            if await fetchFiles(fetch, binding) {
                changedHere = true
            } else {
                ok = false
            }
            for path in fetch {
                guard let remoteFile = listing.files[path], let now = Self.stat(root.appendingPathComponent(path)) else { continue }
                current.files[path] = .init(size: remoteFile.size, time: remoteFile.time, localSize: now.size, localTime: now.time)
            }
        }
        for path in plan.deleteLocal {
            try? fm.removeItem(at: root.appendingPathComponent(path))
            current.files[path] = nil
            changedHere = true
        }
        // Deleted in the codespace but edited here: the edit wins and is sent back.
        for path in plan.forget { current.files[path] = nil }
        let pushes = plan.push + plan.forget
        if !pushes.isEmpty, isActive { phase = .working("Đang gửi \(pushes.count) file lên codespace…") }
        for path in pushes {
            if !(await push(path, binding, &current)) { ok = false }
        }
        for dir in plan.removeDirs {
            let url = root.appendingPathComponent(dir, isDirectory: true)
            if (try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty == true {
                try? fm.removeItem(at: url)
                changedHere = true
            }
        }
        current.dirs = listing.dirs
        // The hash is kept only when both sides now match: otherwise the next check lists everything again.
        current.hash = ok && pushes.isEmpty && plan.conflicts.isEmpty ? listing.hash : ""
        if isActive {
            conflicts = plan.conflicts
            note = listing.truncated
                ? "Dự án có hơn \(CodespaceScripts.maxEntries) mục: chỉ phần đầu được chép về iPhone (terminal vẫn thấy đủ)."
                : ""
        }
        if changedHere, isActive {
            workspace?.reloadTree()
            workspace?.reloadOpenTabsFromDisk()
        }
        log("sync: \(fetch.count) in, \(pushes.count) out, \(plan.deleteLocal.count) removed, \(plan.conflicts.count) conflicts")
        guard ok else { return failed(binding, "Một số file chưa đồng bộ được: sẽ thử lại.") }
        finish(binding, changed: !plan.isEmpty)
        return true
    }

    private func finish(_ binding: Project, changed: Bool) {
        lastSync = Date()
        interval = changed ? 20 : min(interval * 2, 300)
        if active == binding, case .working = phase { phase = .idle }
        if active == binding, case .failed = phase { phase = .idle }
    }

    private func failed(_ binding: Project, _ reason: String) -> Bool {
        if active == binding { phase = .failed(reason) }
        interval = 20
        return false
    }

    /// Copies `paths` from the codespace into the iPhone copy in one compressed stream (tar in the codespace, tar in
    /// the VM writing into the shared folder). The list of paths goes through a file: it can exceed a command line.
    private func fetchFiles(_ paths: [String], _ binding: Project) async -> Bool {
        let fm = FileManager.default
        let transfer = Self.container.appendingPathComponent(".transfer", isDirectory: true)
        try? fm.createDirectory(at: transfer, withIntermediateDirectories: true)
        let list = transfer.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? fm.removeItem(at: list) }
        let body = paths.map { "./" + $0 }.joined(separator: "\n") + "\n"
        guard (try? body.write(to: list, atomically: true, encoding: .utf8)) != nil else { return false }
        let runtime = AlpineRuntimeService.shared
        let destination = runtime.guestPath(for: localURL(binding))
        let result = await exec(binding, CodespaceScripts.fetchScript, [binding.remoteRoot],
                                stdin: runtime.guestPath(for: list),
                                pipeTo: "tar -xzf - -o -C " + CodespaceScripts.quote(destination), timeout: 900)
        if result.code != 0 { log("fetch failed (exit \(result.code))", level: "warning") }
        return result.code == 0
    }

    /// Sends one file of the copy to the codespace and records both sides.
    private func push(_ path: String, _ binding: Project, _ current: inout CodespaceManifest) async -> Bool {
        let local = localURL(binding).appendingPathComponent(path)
        // Gone meanwhile (deleted after saving): its deletion is sent on its own.
        guard let before = Self.stat(local) else { return true }
        let result = await exec(binding, CodespaceScripts.pushScript, [remote(binding, path)],
                                stdin: AlpineRuntimeService.shared.guestPath(for: local))
        let meta = result.output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("META\t") }
        let parts = meta?.split(separator: "\t") ?? []
        guard result.code == 0, parts.count == 3, let size = Int64(parts[1]) else {
            log("send failed (exit \(result.code))", level: "warning")
            return false
        }
        current.files[path] = .init(size: size, time: String(parts[2]), localSize: before.size, localTime: before.time)
        current.localDeletes.remove(path)
        return true
    }

    // MARK: - Changes made on the iPhone

    /// A save, new folder, rename or deletion in the open workspace (WorkspaceManager.onWorkspaceMutation).
    public func handle(_ event: WorkspaceMutationEvent, root: URL?) {
        guard let binding = active, let root, Self.canonical(root) == Self.canonical(localURL(binding)) else { return }
        touch()
        if case .upsertFile(let path, _) = event {
            guard !pendingUpserts.contains(path) else { return }
            pendingUpserts.insert(path)
        }
        Task { _ = await serial { await self.send(event, binding) } }
    }

    private func send(_ event: WorkspaceMutationEvent, _ binding: Project) async -> Bool {
        var current = manifest(binding.name)
        defer { save(current, for: binding.name) }
        switch event {
        case .upsertFile(let path, _):
            pendingUpserts.remove(path)
            guard CodespaceScripts.isSafeRelative(path), !CodespaceScripts.isSkipped(path) else { return true }
            // Not running: the next check sends it (the copy then differs from what was recorded).
            guard await reachable(binding) else { return false }
            if active == binding { phase = .working("Đang gửi \((path as NSString).lastPathComponent)…") }
            let sent = await push(path, binding, &current)
            if active == binding, case .working = phase { phase = sent ? .idle : .failed("Chưa gửi được \(path): sẽ thử lại.") }
            return sent
        case .deleteItem(let path, _):
            guard CodespaceScripts.isSafeRelative(path) else { return true }
            current.remove(path)
            current.localDeletes.insert(path)
            guard await reachable(binding) else { return false }
            let result = await exec(binding, CodespaceScripts.deleteScript, [remote(binding, path)])
            if result.code == 0 { current.localDeletes.remove(path) }
            return result.code == 0
        case .renameItem(let old, let new, _):
            guard CodespaceScripts.isSafeRelative(old), CodespaceScripts.isSafeRelative(new) else { return true }
            if await reachable(binding) {
                let result = await exec(binding, CodespaceScripts.renameScript, [remote(binding, old), remote(binding, new)])
                if result.code == 0 {
                    current.move(old, to: new)
                    return true
                }
            }
            // Not done there: the old path is deleted and the new one sent on the next check.
            current.remove(old)
            current.localDeletes.insert(old)
            return false
        case .createDirectory(let path):
            guard CodespaceScripts.isSafeRelative(path), await reachable(binding) else { return false }
            let result = await exec(binding, CodespaceScripts.mkdirScript, [remote(binding, path)])
            if result.code == 0 { current.dirs.insert(path) }
            return result.code == 0
        }
    }

    /// Files changed on both sides: take the codespace's version, or send the iPhone's.
    public func resolveConflicts(keepLocal: Bool) {
        guard let binding = active, !conflicts.isEmpty else { return }
        let paths = conflicts
        touch()
        Task {
            _ = await serial {
                var current = self.manifest(binding.name)
                defer { self.save(current, for: binding.name) }
                guard await self.reachable(binding) else { return false }
                var ok = true
                if keepLocal {
                    for path in paths {
                        if !(await self.push(path, binding, &current)) { ok = false }
                    }
                } else {
                    // Forgetting them makes the next check copy the codespace's version.
                    for path in paths { current.files[path] = nil }
                    let root = self.localURL(binding)
                    for path in paths { try? FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
                }
                current.hash = ""
                self.conflicts = []
                return ok
            }
            requestSync(force: true)
        }
    }

    // MARK: - The iPhone copy

    /// Size and modification time of a file of the copy; nil when it is missing or a folder.
    nonisolated static func stat(_ url: URL) -> CodespaceLocalFile? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]),
              values.isDirectory != true else { return nil }
        return CodespaceLocalFile(size: Int64(values.fileSize ?? 0),
                                  time: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
    }

    /// The copy's files and folders relative to `root`, as the codespace lists them: skipped folders and files over
    /// the size limit are left out (they are never copied either way).
    nonisolated static func scan(_ root: URL) -> (files: [String: CodespaceLocalFile], dirs: Set<String>) {
        var files: [String: CodespaceLocalFile] = [:]
        var dirs: Set<String> = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let base = root.path
        let resolvedBase = canonical(root)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return ([:], []) }
        let limit = Int64(CodespaceScripts.maxFileKiB) * 1024
        for case let url as URL in walker {
            let path = url.path
            let relative: String
            if path.hasPrefix(base + "/") {
                relative = String(path.dropFirst(base.count + 1))
            } else {
                let resolved = canonical(url)
                guard resolved.hasPrefix(resolvedBase + "/") else { continue }
                relative = String(resolved.dropFirst(resolvedBase.count + 1))
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true {
                if CodespaceScripts.skippedFolders.contains(url.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                dirs.insert(relative)
            } else {
                let size = Int64(values.fileSize ?? 0)
                guard size <= limit else { continue }
                files[relative] = CodespaceLocalFile(size: size, time: values.contentModificationDate?.timeIntervalSince1970 ?? 0)
            }
        }
        return (files, dirs)
    }
}
