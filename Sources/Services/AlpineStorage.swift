import Foundation

public enum AlpineStorageLocation: String, CaseIterable, Identifiable {
    /// Application Support inside the app container: hidden from Files and lost when the app is re-signed with another bundle id.
    /// Only kept for installs made by older builds until they are migrated automatically.
    case appSupport
    /// Documents/Alpine — the default. Visible in Files › On My iPhone › 3012 when File Sharing is enabled while signing.
    case documents
    /// A folder chosen in Files; survives re-signing (ESign, AltStore, Sideloadly...) and can be shared by several signed copies.
    case custom

    public var id: String { rawValue }
}

/// UserDefaults keys shared by `AlpineStorage` and the launch-time bootstrap below.
enum AlpineStorageKeys {
    static let location = "3012.alpine.storage.location"
    static let bookmark = "3012.alpine.storage.bookmark"
    static let folderName = "3012.alpine.storage.folderName"
    static let subfolder = "3012-Alpine"
}

/// Runs once at launch, before `WorkspaceManager` / `AlpineRuntimeService` exist (App.init), so nothing has to be
/// re-pointed afterwards. Makes the shared Documents folder (visible in Files) the default home of Alpine and moves
/// an install made by an older build out of the hidden app container with cheap same-volume renames.
enum AlpineStorageBootstrap {
    static func migrateIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: AlpineStorageKeys.location) == nil else { return }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012/alpine", isDirectory: true)
        let shared = docs.appendingPathComponent("Alpine", isDirectory: true)

        let hiddenInstalled = fm.fileExists(atPath: appSupport.appendingPathComponent("data").path)
        let sharedInstalled = fm.fileExists(atPath: shared.appendingPathComponent("data").path)

        if !hiddenInstalled {
            defaults.set(AlpineStorageLocation.documents.rawValue, forKey: AlpineStorageKeys.location)
            return
        }
        if sharedInstalled {
            // Two installs: never guess which one the user wants, keep the one they already use.
            defaults.set(AlpineStorageLocation.appSupport.rawValue, forKey: AlpineStorageKeys.location)
            return
        }
        do {
            try? fm.removeItem(at: shared)   // an empty shell from a previous failed attempt
            try fm.moveItem(at: appSupport, to: shared)
        } catch {
            defaults.set(AlpineStorageLocation.appSupport.rawValue, forKey: AlpineStorageKeys.location)
            return
        }
        // Projects used to be folders directly in Documents; they now live in Alpine's /workspace.
        let projects = shared.appendingPathComponent("workspace", isDirectory: true)
        try? fm.createDirectory(at: projects, withIntermediateDirectories: true)
        let skip: Set<String> = ["Alpine", "Inbox", "_RemoteVPS"]
        let items = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for item in items where !skip.contains(item.lastPathComponent) {
            let dest = projects.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) { continue }
            try? fm.moveItem(at: item, to: dest)
        }
        defaults.set(AlpineStorageLocation.documents.rawValue, forKey: AlpineStorageKeys.location)
    }
}

/// Decides where the Alpine root filesystem (`data/` + `meta.db`) lives, so installed packages survive
/// re-signing the IPA. Switching moves the existing install (or reuses one that is already there).
@MainActor
public final class AlpineStorage: ObservableObject {
    public static let shared = AlpineStorage()

    private static let locationKey = AlpineStorageKeys.location
    private static let bookmarkKey = AlpineStorageKeys.bookmark
    private static let folderNameKey = AlpineStorageKeys.folderName
    private static let subfolder = AlpineStorageKeys.subfolder

    @Published public private(set) var location: AlpineStorageLocation
    @Published public private(set) var customFolderName: String?
    @Published public private(set) var isMigrating = false
    @Published public var message: String = ""
    /// Custom folder access must stay open for the whole app lifetime (the kernel keeps files open).
    private var scopedFolder: URL?
    private var resolvedCustomRoot: URL?

    private init() {
        // `AlpineStorageBootstrap` already ran in App.init; without a saved choice the shared folder is the default.
        let raw = UserDefaults.standard.string(forKey: Self.locationKey) ?? AlpineStorageLocation.documents.rawValue
        location = AlpineStorageLocation(rawValue: raw) ?? .documents
        customFolderName = UserDefaults.standard.string(forKey: Self.folderNameKey)
        if location == .custom {
            if let root = Self.resolveBookmark(keepScope: { self.scopedFolder = $0 }) {
                resolvedCustomRoot = root
            } else {
                location = .appSupport
                message = "Không mở lại được thư mục Alpine đã chọn trong Files — đang dùng bộ nhớ trong app."
            }
        }
    }

    /// Folder that holds all projects. In the shared layout this is Alpine's own `/workspace`
    /// (`<alpine folder>/workspace`), so projects live inside the "OS" and show up in Files with it.
    /// With the default in-app storage the legacy layout stays: every project is a folder in Documents.
    public var projectsDirectory: URL {
        Self.projects(location: location, root: rootDirectory)
    }

    public var usesSharedLayout: Bool { location != .appSupport }

    nonisolated static func projects(location: AlpineStorageLocation, root: URL) -> URL {
        if location == .appSupport {
            return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }
        return root.appendingPathComponent("workspace", isDirectory: true)
    }

    /// Creates `workspace/` and a README that explains the layout (idempotent).
    public func ensureLayout() {
        guard usesSharedLayout else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: projectsDirectory, withIntermediateDirectories: true)
        let readme = rootDirectory.appendingPathComponent("README.txt")
        guard !fm.fileExists(atPath: readme.path) else { return }
        let text = """
        3012 — Alpine Linux (shared storage)

        data/       The Alpine filesystem: /usr, /etc, /root (home of root), /home (users), /opt, /var ...
                    Safe to browse and back up. Edit files here only when 3012 is closed.
        meta.db     File permissions/ownership for data/ (SQLite). Keep it together with data/ — and with
                    meta.db-wal / meta.db-shm when they exist (3012 folds them into meta.db every time it goes
                    to the background, so copying while the app is closed is safe).
        workspace/  Alpine's /workspace: every project lives here (one sub-folder per project).

        To reuse this Alpine after re-signing the IPA (ESign, AltStore, Sideloadly...):
        open 3012 > Terminal > + > "Alpine data location" > pick the folder that contains this file.
        Do not run two copies of the app on this folder at the same time.
        """
        try? text.write(to: readme, atomically: true, encoding: .utf8)
    }

    /// Folder that contains `data/` and `meta.db`.
    public var rootDirectory: URL {
        switch location {
        case .appSupport: return Self.appSupportRoot
        case .documents: return Self.documentsRoot
        case .custom: return resolvedCustomRoot ?? Self.appSupportRoot
        }
    }

    public var displayPath: String {
        switch location {
        case .appSupport: return "App › Application Support/3012/alpine"
        case .documents: return "Files › On My iPhone › Cityiscoding › Alpine"
        case .custom: return "Files › " + (customFolderName ?? "?") + " › " + Self.subfolder
        }
    }

    private static var appSupportRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012/alpine", isDirectory: true)
    }

    private static var documentsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Alpine", isDirectory: true)
    }

    private static func resolveBookmark(keepScope: (URL) -> Void) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        keepScope(url)
        if stale, let fresh = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: bookmarkKey)
        }
        return url.appendingPathComponent(subfolder, isDirectory: true)
    }

    /// False when the IPA was re-signed without "File Sharing": Documents then stays hidden in Files.
    public var fileSharingEnabled: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool) ?? false
    }

    // MARK: - Switching

    /// Moves Alpine to `target`. For `.custom`, `folder` is the folder picked in Files.
    /// Must not be called while the emulated kernel is running (it keeps files open): the caller checks `canSwitchNow`.
    public func switchLocation(to target: AlpineStorageLocation, folder: URL? = nil) async -> Bool {
        guard !isMigrating else { return false }
        guard AlpineRuntimeService.shared.canChangeStorage else {
            message = "Alpine đang chạy. Hãy thoát hẳn app (vuốt tắt) rồi mở lại, sau đó đổi thư mục lưu trữ trước khi mở terminal."
            return false
        }
        let oldRoot = rootDirectory
        let oldProjects = projectsDirectory
        let oldLocation = location
        var newRoot: URL
        var newScope: URL?
        var bookmark: Data?

        switch target {
        case .appSupport:
            newRoot = Self.appSupportRoot
        case .documents:
            newRoot = Self.documentsRoot
        case .custom:
            guard let folder else { return false }
            if folder.path.contains("Mobile Documents") || folder.path.contains("CloudDocs") {
                message = "Không dùng iCloud Drive: cơ sở dữ liệu của Alpine bị đồng bộ sẽ hỏng. Hãy chọn thư mục trong “Trên iPhone này”."
                return false
            }
            guard folder.startAccessingSecurityScopedResource() else {
                message = "iOS không cấp quyền truy cập thư mục đã chọn."
                return false
            }
            newScope = folder
            guard let data = try? folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) else {
                folder.stopAccessingSecurityScopedResource()
                message = "Không tạo được bookmark cho thư mục này."
                return false
            }
            bookmark = data
            newRoot = folder.appendingPathComponent(Self.subfolder, isDirectory: true)
        }

        if newRoot.standardizedFileURL == oldRoot.standardizedFileURL && target == location {
            newScope?.stopAccessingSecurityScopedResource()
            return true
        }

        isMigrating = true
        message = "Đang chuyển dữ liệu Alpine…"
        let newProjects = Self.projects(location: target, root: newRoot)
        let result: Result<Bool, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let reused = try Self.migrate(from: oldRoot, to: newRoot)
                // A re-used Alpine already owns its projects; otherwise carry the current projects over.
                if !reused {
                    try Self.relocateProjects(from: oldProjects, to: newProjects, oldIsDocuments: oldLocation == .appSupport)
                }
                return .success(reused)
            } catch { return .failure(error) }
        }.value
        isMigrating = false

        switch result {
        case .failure(let error):
            newScope?.stopAccessingSecurityScopedResource()
            message = "Chuyển dữ liệu thất bại: \(error.localizedDescription)"
            return false
        case .success(let reused):
            scopedFolder?.stopAccessingSecurityScopedResource()
            scopedFolder = newScope
            resolvedCustomRoot = target == .custom ? newRoot : nil
            location = target
            customFolderName = target == .custom ? folder?.lastPathComponent : nil
            UserDefaults.standard.set(target.rawValue, forKey: Self.locationKey)
            UserDefaults.standard.set(customFolderName, forKey: Self.folderNameKey)
            if let bookmark { UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.bookmarkKey) }
            var url = newRoot
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            AlpineRuntimeService.shared.storageDidChange()
            ensureLayout()
            NotificationCenter.default.post(name: .alpineStorageRelocated, object: nil, userInfo: ["oldProjects": oldProjects])
            message = reused
                ? "Đã dùng lại bản Alpine có sẵn trong thư mục này (\(displayPath))."
                : "Đã chuyển Alpine sang \(displayPath)."
            return true
        }
    }

    /// Moves project folders to the new projects directory (move first, copy as a fallback so nothing is lost).
    nonisolated private static func relocateProjects(from old: URL, to new: URL, oldIsDocuments: Bool) throws {
        let fm = FileManager.default
        guard old.standardizedFileURL != new.standardizedFileURL else { return }
        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        let skip: Set<String> = oldIsDocuments ? ["Alpine", "Inbox", "_RemoteVPS"] : []
        let items = (try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for item in items where !skip.contains(item.lastPathComponent) {
            let dest = new.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) { continue }
            do { try fm.moveItem(at: item, to: dest) } catch { try fm.copyItem(at: item, to: dest) }
        }
    }

    /// Returns true when an installation already existed at the destination and was reused as is.
    nonisolated private static func migrate(from old: URL, to new: URL) throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: new.appendingPathComponent("data").path) {
            return true
        }
        try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Prove the destination is writable before copying hundreds of MB.
        let probe = new.deletingLastPathComponent().appendingPathComponent(".3012-write-test-\(UUID().uuidString)")
        try Data("ok".utf8).write(to: probe)
        try? fm.removeItem(at: probe)

        guard fm.fileExists(atPath: old.appendingPathComponent("data").path) else {
            try fm.createDirectory(at: new, withIntermediateDirectories: true)
            return false  // nothing installed yet: the next install goes straight to the new place
        }
        // Same volume (app container -> Documents): a rename is instant and needs no extra disk space.
        try? fm.removeItem(at: new)
        do {
            try fm.moveItem(at: old, to: new)
            return false
        } catch {
            // Different volume / provider: copy into a staging folder first so a half copy is never used.
            let staging = new.deletingLastPathComponent().appendingPathComponent(new.lastPathComponent + ".moving", isDirectory: true)
            try? fm.removeItem(at: staging)
            try fm.copyItem(at: old, to: staging)
            try? fm.removeItem(at: new)
            try fm.moveItem(at: staging, to: new)
            try? fm.removeItem(at: old)
            return false
        }
    }
}

extension Notification.Name {
    /// Posted after Alpine (and the projects folder) moved; userInfo["oldProjects"] is the previous projects folder.
    static let alpineStorageRelocated = Notification.Name("3012.alpineStorageRelocated")
}
