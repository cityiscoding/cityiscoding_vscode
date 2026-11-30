import Foundation

/// One extension on Open VSX (the open marketplace VS Codium, Cursor-like editors and Gitpod use).
public struct MarketplaceExtension: Identifiable, Equatable {
    public var id: String { "\(namespace).\(name)".lowercased() }
    public let namespace: String
    public let name: String
    public let displayName: String
    public let version: String
    public let description: String
    public let iconURL: URL?
    public let downloadCount: Int
    public let rating: Double?
}

/// Details of one extension (latest version for the best target platform).
public struct MarketplaceDetail: Equatable {
    public let item: MarketplaceExtension
    public let targetPlatform: String
    public let downloadURL: URL?
    public let readmeURL: URL?
    public let repository: String?
    public let categories: [String]
    public let versions: [String]
    public let publishedBy: String?
    public let license: String?
    public let engineVSCode: String?
}

/// Search, details, install and update checks against the Open VSX registry, VS Code style: installs the build for
/// the platform Cityiscoding's extension host runs on (Alpine aarch64 in the terminal VM), falls back to linux-arm64 and
/// then to the universal package. The .vsix is installed by `ExtensionManagerService.installVSIX`, so marketplace
/// installs and file imports behave the same (code, commands, webviews, models, settings).
@MainActor
public final class ExtensionMarketplaceService: ObservableObject {
    public static let shared = ExtensionMarketplaceService()

    public enum SortOrder: String, CaseIterable, Identifiable {
        case relevance, downloadCount, rating, timestamp
        public var id: String { rawValue }
    }

    @Published public private(set) var results: [MarketplaceExtension] = []
    @Published public private(set) var searching = false
    @Published public private(set) var installingID: String?
    @Published public private(set) var updates: [String: String] = [:]
    @Published public private(set) var checkingUpdates = false
    @Published public var message = ""
    /// Install newer Open VSX versions of installed extensions automatically (checked at most once a day).
    @Published public var autoUpdate: Bool = UserDefaults.standard.object(forKey: "3012.ext.autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "3012.ext.autoUpdate") }
    }
    private static let autoCheckedKey = "3012.ext.autoUpdateCheckedAt"

    private let api = URL(string: "https://open-vsx.org/api")!
    private var searchTask: Task<Void, Never>?

    private init() {}

    /// Target platforms tried in order (VS Code's `targetPlatform` names).
    private var platforms: [String] {
        AlpineRuntimeService.shared.usesVM ? ["alpine-arm64", "linux-arm64", "universal"] : ["universal"]
    }

    private func getJSON(_ url: URL) async throws -> [String: Any]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 { return nil }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "OpenVSX", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Open VSX trả về HTTP \(http.statusCode)."])
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func parseItem(_ entry: [String: Any]) -> MarketplaceExtension? {
        guard let ns = entry["namespace"] as? String, let name = entry["name"] as? String else { return nil }
        let files = entry["files"] as? [String: Any]
        return MarketplaceExtension(
            namespace: ns,
            name: name,
            displayName: (entry["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
            version: (entry["version"] as? String) ?? "",
            description: (entry["description"] as? String) ?? "",
            iconURL: (files?["icon"] as? String).flatMap(URL.init(string:)),
            downloadCount: (entry["downloadCount"] as? Int) ?? 0,
            rating: entry["averageRating"] as? Double
        )
    }

    /// Debounced search (typing in the search field calls this on every change).
    public func search(_ query: String, sort: SortOrder, debounce: Bool = true) {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            if debounce { try? await Task.sleep(nanoseconds: 350_000_000) }
            guard let self, !Task.isCancelled else { return }
            await self.runSearch(query, sort: sort)
        }
    }

    private func runSearch(_ query: String, sort: SortOrder) async {
        var components = URLComponents(url: api.appendingPathComponent("-/search"), resolvingAgainstBaseURL: false)!
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = [URLQueryItem(name: "size", value: "40"),
                     URLQueryItem(name: "sortBy", value: q.isEmpty && sort == .relevance ? SortOrder.downloadCount.rawValue : sort.rawValue),
                     URLQueryItem(name: "sortOrder", value: "desc")]
        if !q.isEmpty { items.append(URLQueryItem(name: "query", value: q)) }
        components.queryItems = items
        guard let url = components.url else { return }
        searching = true
        defer { searching = false }
        do {
            let root = try await getJSON(url)
            guard !Task.isCancelled else { return }
            results = ((root?["extensions"] as? [[String: Any]]) ?? []).compactMap(Self.parseItem)
            message = results.isEmpty ? "Không tìm thấy extension nào." : ""
        } catch {
            if !Task.isCancelled { message = "Không kết nối được Open VSX: \(error.localizedDescription)" }
        }
    }

    /// Latest (or `version`) metadata for the best platform build.
    public func detail(namespace: String, name: String, version: String? = nil) async throws -> MarketplaceDetail {
        var root: [String: Any]?
        var platform = "universal"
        for candidate in platforms {
            var url = api.appendingPathComponent(namespace).appendingPathComponent(name).appendingPathComponent(candidate)
            if let version { url = url.appendingPathComponent(version) }
            if let found = try await getJSON(url), found["error"] == nil {
                root = found
                platform = candidate
                break
            }
        }
        if root == nil {
            var url = api.appendingPathComponent(namespace).appendingPathComponent(name)
            if let version { url = url.appendingPathComponent(version) }
            root = try await getJSON(url)
        }
        guard let root, let item = Self.parseItem(root) else {
            throw NSError(domain: "OpenVSX", code: 404, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy \(namespace).\(name) trên Open VSX."])
        }
        if let target = root["targetPlatform"] as? String { platform = target }
        let files = root["files"] as? [String: Any]
        let versions = ((root["allVersions"] as? [String: Any]) ?? [:]).keys
            .filter { $0 != "latest" && $0 != "pre-release" }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        let engines = root["engines"] as? [String: Any]
        let publishedBy = (root["publishedBy"] as? [String: Any])?["loginName"] as? String
        return MarketplaceDetail(
            item: item,
            targetPlatform: platform,
            downloadURL: (files?["download"] as? String).flatMap(URL.init(string:)),
            readmeURL: (files?["readme"] as? String).flatMap(URL.init(string:)),
            repository: root["repository"] as? String,
            categories: (root["categories"] as? [String]) ?? [],
            versions: Array(versions.prefix(30)),
            publishedBy: publishedBy,
            license: root["license"] as? String,
            engineVSCode: engines?["vscode"] as? String
        )
    }

    public func readme(_ detail: MarketplaceDetail) async -> String {
        guard let url = detail.readmeURL,
              let (data, _) = try? await URLSession.shared.data(from: url) else { return "" }
        return String(decoding: data.prefix(200_000), as: UTF8.self)
    }

    /// Downloads the .vsix for the best platform and installs it like an imported file.
    public func install(namespace: String, name: String, version: String? = nil,
                        manager: ExtensionManagerService, store: ExtensionStoreService,
                        preferences: EditorPreferences) async {
        let id = "\(namespace).\(name)".lowercased()
        guard installingID == nil else { return }
        installingID = id
        defer { installingID = nil }
        do {
            message = "Đang lấy thông tin \(namespace).\(name)…"
            let info = try await detail(namespace: namespace, name: name, version: version)
            guard let url = info.downloadURL else {
                message = "\(info.item.displayName) không có gói .vsix để tải."
                return
            }
            message = "Đang tải \(info.item.displayName) \(info.item.version) (\(info.targetPlatform))…"
            var request = URLRequest(url: url)
            request.timeoutInterval = 120
            let (temp, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                message = "Không tải được .vsix (HTTP \(http.statusCode))."
                return
            }
            let fm = FileManager.default
            let local = fm.temporaryDirectory.appendingPathComponent("\(id)-\(info.item.version).vsix")
            try? fm.removeItem(at: local)
            try fm.moveItem(at: temp, to: local)
            defer { try? fm.removeItem(at: local) }
            await manager.installVSIX(from: local, store: store, preferences: preferences)
            updates[id] = nil
            message = manager.message
        } catch {
            message = "Không cài được \(namespace).\(name): \(error.localizedDescription)"
        }
    }

    /// Launch / daily: checks Open VSX and installs every newer version (running hosts restart with it).
    public func autoUpdateIfStale(manager: ExtensionManagerService, store: ExtensionStoreService, preferences: EditorPreferences) async {
        guard autoUpdate, !manager.installed.isEmpty else { return }
        let last = UserDefaults.standard.double(forKey: Self.autoCheckedKey)
        if last > 0, Date().timeIntervalSince1970 - last < 24 * 3600 { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.autoCheckedKey)
        await checkUpdates(manager.installed)
        guard !updates.isEmpty else { return }
        var done: [String] = []
        for ext in manager.installed where updates[ext.id] != nil {
            if manager.isBusy { break }
            await install(namespace: ext.publisher, name: ext.name, manager: manager, store: store, preferences: preferences)
            if updates[ext.id] == nil { done.append(ext.displayName) }
        }
        if !done.isEmpty { message = "Đã tự cập nhật: " + done.joined(separator: ", ") }
    }

    /// Compares every installed extension with its latest Open VSX version.
    public func checkUpdates(_ installed: [InstalledExtension]) async {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        defer { checkingUpdates = false }
        var found: [String: String] = [:]
        for ext in installed where ext.publisher != "local" {
            guard let info = try? await detail(namespace: ext.publisher, name: ext.name) else { continue }
            if info.item.version.compare(ext.version, options: .numeric) == .orderedDescending {
                found[ext.id] = info.item.version
            }
        }
        updates = found
        message = found.isEmpty ? "Mọi extension đều là bản mới nhất." : "Có \(found.count) bản cập nhật."
    }
}
