import Foundation

/// The one place that decides where Linux things live in Files. There are only two folders:
///
///     Documents/Linux/home/   Linux's home folder (`~` = /root in the VM), shared live both ways. Every project /
///                             cloned repository is a folder directly in it (/root/<repo>); there is no workspace folder.
///     Documents/Linux/VMs/    virtual disks and installer images
///
/// Older layouts (Documents/Alpine, Documents/VMs, Linux/Alpine, Linux/Files/<vm>, Linux/home/workspace,
/// _ExternalFolders) are folded into it at launch.
/// Nothing is overwritten: a name that already exists gets a "(2)" suffix. Only files this app generated itself
/// (two README files and a path note) are removed.
enum LinuxStorageLayout {
    /// Where system folders that older builds had moved out of a VM's disk are kept until the VM takes them back.
    static let recoveredFolderName = ".cityiscoding-recovered"
    /// Folder names directly under `Linux/` that are never an old per-VM folder.
    private static let reservedNames: Set<String> = ["home", "VMs", "Files", "Extensions"]
    private static let generatedFiles = ["README.txt", "workspace-path.txt"]

    static func root(in documents: URL) -> URL {
        documents.appendingPathComponent("Linux", isDirectory: true)
    }

    static func home(in documents: URL) -> URL {
        root(in: documents).appendingPathComponent("home", isDirectory: true)
    }

    /// Projects live directly in the Linux home (/root): `git clone` there and in the app land in the same place.
    static func projects(in documents: URL) -> URL {
        home(in: documents)
    }

    /// Folders in the home that are not projects (tool folders, app internals). Hidden (dot) folders never are.
    static let nonProjectNames: Set<String> = [
        "Alpine", "_ExternalFolders", "Inbox", "_RemoteVPS", "go", "snap", "perl5", "tu-may-ao-cu", "lost+found",
    ]

    /// Where things this app moved out of the way are kept (hidden, recoverable from Files).
    static func setAside(in documents: URL) -> URL {
        home(in: documents).appendingPathComponent(".cityiscoding-trash", isDirectory: true)
    }

    // MARK: - Flat projects (no workspace folder, no _ExternalFolders)

    /// Set at launch: carries the app's per-project metadata (git remote, branch, baseline) along with a move.
    static var projectMoved: ((URL, URL) -> Void)?
    /// Set at launch: true for a folder the app cloned (its metadata has git.json).
    static var isAppClone: ((URL) -> Bool)?

    @discardableResult
    private static func moveProject(_ source: URL, to destination: URL, fileManager fm: FileManager) -> URL? {
        guard let moved = moveKeepingBoth(source, to: destination, fileManager: fm) else { return nil }
        projectMoved?(source, moved)
        return moved
    }

    /// The old `home/workspace/` folder: its projects move up into the home (= /root). The empty default
    /// "Workspace" project of older builds goes away; a non-empty one is kept as a normal project.
    static func foldWorkspaceFolder(documents: URL, fileManager fm: FileManager = .default) {
        let home = home(in: documents)
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        guard isDirectory(workspace, fileManager: fm) else { return }
        for file in [".cityiscoding-sync-check", ".DS_Store"] {
            let url = workspace.appendingPathComponent(file)
            if exists(url, fileManager: fm) { try? fm.removeItem(at: url) }
        }
        removeIfEmpty(workspace.appendingPathComponent("Workspace"), fileManager: fm)
        for item in children(of: workspace, fileManager: fm) {
            moveProject(item, to: home.appendingPathComponent(item.lastPathComponent), fileManager: fm)
        }
        removeIfEmpty(workspace, fileManager: fm)
    }

    /// `_ExternalFolders/<name>-<hash>` were copies the app made when a repo outside the projects folder was opened
    /// (e.g. a clone in Documents). Each becomes a normal project `<name>`; when that project already exists, the
    /// copy is set aside in the hidden `.cityiscoding-trash` instead of creating "name (2)".
    static func foldExternalMirrors(in container: URL, documents: URL, fileManager fm: FileManager = .default) {
        guard isDirectory(container, fileManager: fm) else { return }
        let home = home(in: documents)
        for item in children(of: container, fileManager: fm) where isDirectory(item, fileManager: fm) {
            var name = item.lastPathComponent
            if let dash = name.range(of: "-", options: .backwards),
               name[dash.upperBound...].count >= 6,
               name[dash.upperBound...].allSatisfy({ $0.isHexDigit }) {
                name = String(name[..<dash.lowerBound])
            }
            if name.isEmpty { name = item.lastPathComponent }
            let target = home.appendingPathComponent(name, isDirectory: true)
            if exists(target, fileManager: fm) {
                moveKeepingBoth(item, to: setAside(in: documents).appendingPathComponent("_ExternalFolders")
                    .appendingPathComponent(item.lastPathComponent), fileManager: fm)
            } else {
                moveProject(item, to: target, fileManager: fm)
            }
        }
        let ds = container.appendingPathComponent(".DS_Store")
        if exists(ds, fileManager: fm) { try? fm.removeItem(at: ds) }
        removeIfEmpty(container, fileManager: fm)
    }

    /// Repositories that older builds cloned straight into Documents (a `.git` folder, or the app's own clone
    /// metadata) move into the home with every other project.
    static func foldClonesInDocuments(documents: URL, fileManager fm: FileManager = .default) {
        let home = home(in: documents)
        for item in children(of: documents, fileManager: fm) where isDirectory(item, fileManager: fm) {
            let name = item.lastPathComponent
            guard !name.hasPrefix("."), !projectSkip.contains(name), name != "_ExternalFolders" else { continue }
            let isRepo = exists(item.appendingPathComponent(".git"), fileManager: fm) || (isAppClone?(item) ?? false)
            guard isRepo else { continue }
            let target = home.appendingPathComponent(name, isDirectory: true)
            if exists(target, fileManager: fm) {
                moveKeepingBoth(item, to: setAside(in: documents).appendingPathComponent("Documents")
                    .appendingPathComponent(name), fileManager: fm)
            } else {
                moveProject(item, to: target, fileManager: fm)
            }
        }
    }

    static func vmBundles(in documents: URL) -> URL {
        root(in: documents).appendingPathComponent("VMs", isDirectory: true)
    }

    /// Root filesystem of the iSH emulator (only builds without QEMU boot it; old installs are kept here).
    static func emulatorRoot(in documents: URL) -> URL {
        home(in: documents).appendingPathComponent("Alpine", isDirectory: true)
    }

    // MARK: - File helpers

    /// Also true for a dangling symlink, so it counts as a name collision.
    static func exists(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    static func isDirectory(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    static func installed(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        exists(url.appendingPathComponent("data"), fileManager: fm)
    }

    private static func children(of url: URL, fileManager fm: FileManager) -> [URL] {
        let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
        return names.sorted().map { url.appendingPathComponent($0) }
    }

    /// `destination` itself when free, else "name (2)", "name (3)" … next to it.
    static func freeName(_ destination: URL, fileManager fm: FileManager = .default) -> URL {
        guard exists(destination, fileManager: fm) else { return destination }
        let parent = destination.deletingLastPathComponent()
        let name = destination.lastPathComponent
        for index in 2...999 {
            let candidate = parent.appendingPathComponent("\(name) (\(index))")
            if !exists(candidate, fileManager: fm) { return candidate }
        }
        return parent.appendingPathComponent(name + " " + UUID().uuidString)
    }

    /// Moves one item, never over an existing one. Returns where it went (nil when the move failed).
    @discardableResult
    static func moveKeepingBoth(_ source: URL, to destination: URL, fileManager fm: FileManager = .default) -> URL? {
        let from = source.standardizedFileURL.path
        let to = destination.standardizedFileURL.path
        guard exists(source, fileManager: fm), from != to, !to.hasPrefix(from + "/") else { return nil }
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = freeName(destination, fileManager: fm)
        do {
            try fm.moveItem(at: source, to: target)
            return target
        } catch {
            return nil
        }
    }

    /// Moves everything inside `source` into `destination` and removes `source` once it is empty.
    static func moveContents(of source: URL, into destination: URL, skipping skip: Set<String> = [], fileManager fm: FileManager = .default) {
        guard isDirectory(source, fileManager: fm) else { return }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in children(of: source, fileManager: fm) where !skip.contains(item.lastPathComponent) {
            moveKeepingBoth(item, to: destination.appendingPathComponent(item.lastPathComponent), fileManager: fm)
        }
        removeIfEmpty(source, fileManager: fm)
    }

    static func removeIfEmpty(_ url: URL, fileManager fm: FileManager = .default) {
        guard isDirectory(url, fileManager: fm) else { return }
        let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? [""]
        if names.allSatisfy({ $0 == ".DS_Store" }) { try? fm.removeItem(at: url) }
    }

    // MARK: - Old layouts

    /// A per-VM folder of older builds: it held the guest's /root and /home (and later /etc, /opt, /var).
    static func looksLikeVMFiles(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        guard isDirectory(url, fileManager: fm), !installed(url, fileManager: fm),
              !exists(url.appendingPathComponent("meta.db"), fileManager: fm),
              !exists(url.appendingPathComponent("workspace"), fileManager: fm) else { return false }
        return exists(url.appendingPathComponent("root"), fileManager: fm)
            || exists(url.appendingPathComponent("home"), fileManager: fm)
    }

    /// `<folder>/root` becomes part of the shared home; system folders are set aside for the VM to take back.
    static func foldVMFiles(_ folder: URL, documents: URL, fileManager fm: FileManager = .default) {
        guard isDirectory(folder, fileManager: fm) else { return }
        let home = home(in: documents)
        let name = folder.lastPathComponent
        moveContents(of: folder.appendingPathComponent("root"), into: home,
                     skipping: [".cityiscoding-linux"], fileManager: fm)
        let recovered = home.appendingPathComponent(recoveredFolderName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        for sub in ["etc", "opt", "var", "home"] {
            let source = folder.appendingPathComponent(sub, isDirectory: true)
            guard isDirectory(source, fileManager: fm) else { continue }
            let marker = source.appendingPathComponent(".cityiscoding-linux")
            if exists(marker, fileManager: fm) { try? fm.removeItem(at: marker) }
            removeIfEmpty(source, fileManager: fm)
            if exists(source, fileManager: fm) {
                moveKeepingBoth(source, to: recovered.appendingPathComponent(sub, isDirectory: true), fileManager: fm)
            }
        }
        let leftRoot = folder.appendingPathComponent("root")
        let marker = leftRoot.appendingPathComponent(".cityiscoding-linux")
        if exists(marker, fileManager: fm) { try? fm.removeItem(at: marker) }
        removeIfEmpty(leftRoot, fileManager: fm)
        for file in generatedFiles {
            let url = folder.appendingPathComponent(file)
            if exists(url, fileManager: fm) { try? fm.removeItem(at: url) }
        }
        removeIfEmpty(folder, fileManager: fm)
    }

    /// An old `Alpine/` folder: its projects join the shared workspace; an emulator install moves under home.
    static func foldEmulatorFolder(_ folder: URL, documents: URL, fileManager fm: FileManager = .default) {
        guard isDirectory(folder, fileManager: fm) else { return }
        moveContents(of: folder.appendingPathComponent("workspace"), into: projects(in: documents), fileManager: fm)
        if !installed(folder, fileManager: fm) {
            let readme = folder.appendingPathComponent("README.txt")
            if exists(readme, fileManager: fm) { try? fm.removeItem(at: readme) }
            removeIfEmpty(folder, fileManager: fm)
        }
        if exists(folder, fileManager: fm) {
            moveKeepingBoth(folder, to: emulatorRoot(in: documents), fileManager: fm)
        }
    }

    /// Folds every per-VM folder inside `container` (the old `Linux/` or `Linux/Files/`) into the shared home.
    /// `preferred` (the terminal VM) goes first so its files keep their plain names.
    static func foldVMFolders(in container: URL, documents: URL, preferred: String?, fileManager fm: FileManager = .default) {
        let insideFiles = container.lastPathComponent == "Files"
        let folders = children(of: container, fileManager: fm).filter { item in
            if !insideFiles, reservedNames.contains(item.lastPathComponent) { return false }
            return looksLikeVMFiles(item, fileManager: fm)
        }
        let ordered = folders.sorted { a, _ in a.lastPathComponent == preferred }
        for folder in ordered { foldVMFiles(folder, documents: documents, fileManager: fm) }
    }

    /// Brings every older layout into `Linux/{home,VMs}`. Cheap when there is nothing to do; safe to repeat.
    static func migrate(documents: URL, preferredVMName: String? = nil, fileManager fm: FileManager = .default) {
        let linux = root(in: documents)
        // Virtual disks first, so nothing below can mistake them for something else.
        let oldVMs = documents.appendingPathComponent("VMs", isDirectory: true)
        if isDirectory(oldVMs, fileManager: fm) {
            let destination = vmBundles(in: documents)
            moveContents(of: oldVMs.appendingPathComponent("ISO"), into: destination.appendingPathComponent("ISO"), fileManager: fm)
            moveContents(of: oldVMs, into: destination, fileManager: fm)
        }
        let files = linux.appendingPathComponent("Files", isDirectory: true)
        let staged = documents.appendingPathComponent(".3012-legacy-vm-Files", isDirectory: true)
        foldVMFiles(staged, documents: documents, fileManager: fm)
        foldVMFolders(in: files, documents: documents, preferred: preferredVMName, fileManager: fm)
        removeIfEmpty(files, fileManager: fm)
        foldVMFolders(in: linux, documents: documents, preferred: preferredVMName, fileManager: fm)
        foldEmulatorFolder(documents.appendingPathComponent("Alpine", isDirectory: true), documents: documents, fileManager: fm)
        foldEmulatorFolder(linux.appendingPathComponent("Alpine", isDirectory: true), documents: documents, fileManager: fm)
        // Projects are flat in /root: no workspace folder, no _ExternalFolders copies, no clones in Documents.
        foldWorkspaceFolder(documents: documents, fileManager: fm)
        let home = home(in: documents)
        foldExternalMirrors(in: home.appendingPathComponent("_ExternalFolders", isDirectory: true), documents: documents, fileManager: fm)
        foldExternalMirrors(in: documents.appendingPathComponent("_ExternalFolders", isDirectory: true), documents: documents, fileManager: fm)
        foldClonesInDocuments(documents: documents, fileManager: fm)
    }

    /// Creates the two folders and the note that explains them (idempotent).
    static func ensureFolders(documents: URL, fileManager fm: FileManager = .default) {
        try? fm.createDirectory(at: home(in: documents), withIntermediateDirectories: true)
        let readme = root(in: documents).appendingPathComponent("README.txt")
        let text = """
        Cityiscoding — Linux

        home/   Thư mục /root (~) của máy ảo Linux, đồng bộ hai chiều. Mỗi dự án / repo clone về là một thư mục
                ngay trong đây (/root/<repo>), cả khi clone trong app lẫn `git clone` trong terminal.
        VMs/    Ổ đĩa ảo và file ISO. /usr, /etc, /var nằm trong ổ đĩa ảo vì cần quyền sở hữu của Linux.

        home/   The Linux VM's /root (~), synced both ways. Every project / cloned repo is a folder in it.
        VMs/    Virtual disks and installer images. /usr, /etc and /var live inside the disks.
        """
        if (try? String(contentsOf: readme, encoding: .utf8)) != text {
            try? text.write(to: readme, atomically: true, encoding: .utf8)
        }
    }

    /// Top-level projects of the very old layout (folders directly in Documents) move into the workspace.
    static let projectSkip: Set<String> = ["Alpine", "Linux", "VMs", "Inbox", "_RemoteVPS", "Extensions", "Skills"]

    @discardableResult
    static func migrateProjects(from documents: URL, to workspace: URL, fileManager fm: FileManager = .default) -> Bool {
        try? fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        guard let items = try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return false }
        var complete = true
        for item in items where !projectSkip.contains(item.lastPathComponent) {
            if moveKeepingBoth(item, to: workspace.appendingPathComponent(item.lastPathComponent), fileManager: fm) == nil { complete = false }
        }
        return complete
    }
}
