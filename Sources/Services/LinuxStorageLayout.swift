import Foundation

/// Launch-only layout work. Whole directories move atomically; conflicts stay at their old paths.
/// No completion flag: a locked/protected directory is tried again on the next launch.
enum LinuxStorageLayout {
    static func root(in documents: URL) -> URL {
        documents.appendingPathComponent("Linux", isDirectory: true)
    }

    static func alpineRoot(in documents: URL) -> URL {
        root(in: documents).appendingPathComponent("Alpine", isDirectory: true)
    }

    static func vmBundles(in documents: URL) -> URL {
        root(in: documents).appendingPathComponent("VMs", isDirectory: true)
    }

    static func vmFiles(in documents: URL) -> URL {
        root(in: documents).appendingPathComponent("Files", isDirectory: true)
    }

    static func exists(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        // Unlike fileExists, lstat-style attributes also see a dangling symlink as a collision.
        (try? fm.attributesOfItem(atPath: url.path)) != nil
    }

    static func isDirectory(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    @discardableResult
    static func ensureDirectory(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        if exists(url, fileManager: fm) { return isDirectory(url, fileManager: fm) }
        let parent = url.deletingLastPathComponent()
        guard parent != url, ensureDirectory(parent, fileManager: fm) else { return false }
        do { try fm.createDirectory(at: url, withIntermediateDirectories: false); return true }
        catch { return isDirectory(url, fileManager: fm) }
    }

    /// Never merge installations, overwrite a destination, delete a shell, or copy a partial install.
    @discardableResult
    static func migrateItem(from source: URL, to destination: URL, fileManager fm: FileManager = .default) -> Bool {
        let from = source.standardizedFileURL.path
        let to = destination.standardizedFileURL.path
        guard from != to, !to.hasPrefix(from + "/"), !from.hasPrefix(to + "/"),
              exists(source, fileManager: fm), !exists(destination, fileManager: fm),
              ensureDirectory(destination.deletingLastPathComponent(), fileManager: fm) else { return false }
        do { try fm.moveItem(at: source, to: destination); return true }
        catch { return false }
    }

    static func installed(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        exists(url.appendingPathComponent("data"), fileManager: fm)
    }

    static func safeVMName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ."))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "VM" : String(cleaned.prefix(60))
    }

    /// A pre-layout VM called Alpine occupies the new install path. Only root/home-shaped VM folders
    /// qualify; an actual Alpine installation (data/meta.db/workspace) must never be moved as VM files.
    static func looksLikeVMFiles(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        guard isDirectory(url, fileManager: fm), !installed(url, fileManager: fm),
              !exists(url.appendingPathComponent("meta.db"), fileManager: fm),
              !exists(url.appendingPathComponent("workspace"), fileManager: fm) else { return false }
        return exists(url.appendingPathComponent("root"), fileManager: fm)
            || exists(url.appendingPathComponent("home"), fileManager: fm)
    }

    static func migrateVMStorage(documents: URL, fileManager fm: FileManager = .default) {
        // A whole-root move keeps a VM library together if another library already occupies the new root.
        migrateItem(from: documents.appendingPathComponent("VMs", isDirectory: true),
                    to: vmBundles(in: documents), fileManager: fm)
        let linux = root(in: documents)
        let items = (try? fm.contentsOfDirectory(at: linux, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            let name = item.lastPathComponent
            if name == "Files" { continue }
            if ["Alpine", "VMs", "Extensions"].contains(name), !looksLikeVMFiles(item, fileManager: fm) { continue }
            guard isDirectory(item, fileManager: fm) else { continue }
            migrateItem(from: item, to: vmFiles(in: documents).appendingPathComponent(name, isDirectory: true), fileManager: fm)
        }
        // A VM actually named Files cannot be renamed into its own child. Stage it outside Linux first;
        // the fixed staging path is itself collision-checked and is resumed after an interrupted launch.
        let files = vmFiles(in: documents)
        let staged = documents.appendingPathComponent(".3012-legacy-vm-Files", isDirectory: true)
        if looksLikeVMFiles(files, fileManager: fm) {
            migrateItem(from: files, to: staged, fileManager: fm)
        }
        migrateItem(from: staged, to: files.appendingPathComponent("Files", isDirectory: true), fileManager: fm)
    }

    static func defaultVMBundles(in documents: URL) -> URL {
        let legacy = documents.appendingPathComponent("VMs", isDirectory: true)
        return exists(legacy) ? legacy : vmBundles(in: documents)
    }

    static func defaultVMFiles(named name: String, in documents: URL) -> URL {
        let legacy = root(in: documents).appendingPathComponent(name, isDirectory: true)
        if name == "Files" {
            let staged = documents.appendingPathComponent(".3012-legacy-vm-Files", isDirectory: true)
            if exists(staged) { return staged }
        }
        // On a conflict/failure keep serving the original files, not a fresh empty folder.
        if !["Alpine", "VMs", "Files", "Extensions"].contains(name), exists(legacy) { return legacy }
        if looksLikeVMFiles(legacy) { return legacy }
        return vmFiles(in: documents).appendingPathComponent(name, isDirectory: true)
    }

    static func defaultAlpineRoot(in documents: URL) -> URL {
        let legacy = documents.appendingPathComponent("Alpine", isDirectory: true)
        let current = alpineRoot(in: documents)
        if installed(legacy) || (exists(legacy) && !exists(current)) { return legacy }
        return current
    }

    static let projectSkip: Set<String> = ["Alpine", "Linux", "VMs", "Inbox", "_RemoteVPS", "Extensions"]

    /// Only the old hidden-install upgrade relocates top-level projects. Linux must never enter workspace.
    static func migrateProjects(from documents: URL, to workspace: URL, fileManager fm: FileManager = .default) -> Bool {
        guard ensureDirectory(workspace, fileManager: fm),
              let items = try? fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return false }
        var complete = true
        for item in items where !projectSkip.contains(item.lastPathComponent) {
            if !migrateItem(from: item, to: workspace.appendingPathComponent(item.lastPathComponent), fileManager: fm) { complete = false }
        }
        return complete
    }
}
