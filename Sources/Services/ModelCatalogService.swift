import Foundation

/// Keeps the model lists fresh (like the model picker in Cursor): every configured provider is re-queried on a
/// schedule or on demand, and Cursor's own model catalogue can be downloaded with a Cursor API key.
@MainActor
public final class ModelCatalogService: ObservableObject {
    public static let shared = ModelCatalogService()

    public enum Interval: Int, CaseIterable, Identifiable {
        case sixHours = 21_600
        case daily = 86_400
        case weekly = 604_800

        public var id: Int { rawValue }
        public var seconds: TimeInterval { TimeInterval(rawValue) }
        public var title: String {
            switch self {
            case .sixHours: return "Mỗi 6 giờ"
            case .daily: return "Mỗi ngày"
            case .weekly: return "Mỗi tuần"
            }
        }
    }

    private enum Keys {
        static let auto = "3012.models.autoUpdate"
        static let interval = "3012.models.interval"
        static let cursorModels = "3012.models.cursor.list"
        static let cursorUpdated = "3012.models.cursor.updated"
        static let lastAll = "3012.models.lastAll"
        static let cursorKey = "cursor.apikey"
    }

    @Published public var autoUpdate: Bool {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: Keys.auto) }
    }
    @Published public var interval: Interval {
        didSet { UserDefaults.standard.set(interval.rawValue, forKey: Keys.interval) }
    }
    @Published public private(set) var cursorModels: [AIModelInfo] = []
    @Published public private(set) var cursorUpdatedAt: Date?
    @Published public private(set) var lastAllUpdate: Date?
    @Published public private(set) var isUpdating = false
    @Published public private(set) var message = ""

    private init() {
        let defaults = UserDefaults.standard
        autoUpdate = (defaults.object(forKey: Keys.auto) as? Bool) ?? true
        interval = Interval(rawValue: defaults.integer(forKey: Keys.interval)) ?? .sixHours
        if let data = defaults.data(forKey: Keys.cursorModels),
           let decoded = try? JSONDecoder().decode([AIModelInfo].self, from: data) {
            cursorModels = decoded
        }
        cursorUpdatedAt = defaults.object(forKey: Keys.cursorUpdated) as? Date
        lastAllUpdate = defaults.object(forKey: Keys.lastAll) as? Date
    }

    // MARK: - Cursor API key (Keychain)

    public var cursorAPIKey: String {
        get { KeychainVault.loadString(forKey: Keys.cursorKey) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { KeychainVault.delete(forKey: Keys.cursorKey) }
            else { KeychainVault.saveString(trimmed, forKey: Keys.cursorKey) }
            objectWillChange.send()
        }
    }

    public var hasCursorKey: Bool { !cursorAPIKey.isEmpty }

    // MARK: - Updating

    /// Called at launch / when the agent panel opens: refreshes everything when the last update is too old.
    public func autoUpdateIfNeeded(aiService: AIAgentService) async {
        guard autoUpdate, !isUpdating else { return }
        if let last = lastAllUpdate, Date().timeIntervalSince(last) < interval.seconds { return }
        await updateAll(aiService: aiService, announce: false)
    }

    /// Re-queries every provider that can be queried plus the Cursor catalogue (when a key is saved).
    public func updateAll(aiService: AIAgentService, announce: Bool = true) async {
        guard !isUpdating else { return }
        isUpdating = true
        defer { isUpdating = false }
        var updated = 0
        var failed = 0
        for profile in aiService.profiles where profile.format != .customPost && profile.format != .appleOnDevice {
            if profile.requiresAPIKey && aiService.apiKey(for: profile).isEmpty { continue }
            let ok = await aiService.refreshModels(for: profile.id, announceChanges: announce)
            if ok { updated += 1 } else { failed += 1 }
        }
        var cursorNote = ""
        if hasCursorKey {
            let ok = await fetchCursorCatalog()
            cursorNote = ok ? ", Cursor: \(cursorModels.count) model" : ", Cursor: lỗi"
        }
        lastAllUpdate = Date()
        UserDefaults.standard.set(lastAllUpdate, forKey: Keys.lastAll)
        message = "Đã cập nhật \(updated) nhà cung cấp" + (failed > 0 ? " (\(failed) lỗi)" : "") + cursorNote
    }

    /// Downloads the Cursor catalogue only.
    @discardableResult
    public func updateCursorCatalog() async -> Bool {
        guard !isUpdating else { return false }
        isUpdating = true
        defer { isUpdating = false }
        return await fetchCursorCatalog()
    }

    /// Official endpoint: GET https://api.cursor.com/v0/models (API key from the Cursor dashboard).
    /// Tries Bearer then Basic auth, and the newer /v1 path, because Cursor documents both styles.
    private func fetchCursorCatalog() async -> Bool {
        let key = cursorAPIKey
        guard !key.isEmpty else {
            message = "Chưa nhập Cursor API key."
            return false
        }
        let attempts: [(url: String, basic: Bool)] = [
            ("https://api.cursor.com/v0/models", false),
            ("https://api.cursor.com/v0/models", true),
            ("https://api.cursor.com/v1/models", false)
        ]
        var lastError = "không rõ lỗi"
        for attempt in attempts {
            guard let url = URL(string: attempt.url) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if attempt.basic {
                let token = Data((key + ":").utf8).base64EncodedString()
                request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                guard (200..<300).contains(http.statusCode) else {
                    lastError = "HTTP \(http.statusCode)"
                    continue
                }
                let models = Self.parseModels(data)
                guard !models.isEmpty else {
                    lastError = "danh sách trống"
                    continue
                }
                cursorModels = models
                cursorUpdatedAt = Date()
                if let encoded = try? JSONEncoder().encode(models) {
                    UserDefaults.standard.set(encoded, forKey: Keys.cursorModels)
                }
                UserDefaults.standard.set(cursorUpdatedAt, forKey: Keys.cursorUpdated)
                message = "Đã tải \(models.count) model từ Cursor."
                return true
            } catch {
                lastError = error.localizedDescription
            }
        }
        message = "Không tải được danh mục Cursor: \(lastError)"
        return false
    }

    /// Accepts `{"models": ["a","b"]}`, `{"models": [{"id": ...}]}`, `{"data": [...]}` or a bare array.
    nonisolated static func parseModels(_ data: Data) -> [AIModelInfo] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var items: [Any] = []
        if let dict = json as? [String: Any] {
            items = (dict["models"] as? [Any]) ?? (dict["data"] as? [Any]) ?? []
        } else if let array = json as? [Any] {
            items = array
        }
        var seen = Set<String>()
        var result: [AIModelInfo] = []
        for item in items {
            var id: String?
            var name: String?
            if let text = item as? String {
                id = text
            } else if let dict = item as? [String: Any] {
                id = (dict["id"] as? String) ?? (dict["name"] as? String) ?? (dict["model"] as? String)
                name = (dict["displayName"] as? String) ?? (dict["display_name"] as? String) ?? (dict["name"] as? String)
            }
            guard let modelID = id?.trimmingCharacters(in: .whitespacesAndNewlines), !modelID.isEmpty,
                  seen.insert(modelID).inserted else { continue }
            result.append(AIModelInfo(id: modelID, displayName: name))
        }
        return result.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }
}
