import Foundation

/// Keeps the VS Code API level that the extension host reports (`vscode.version`) at the latest stable VS Code
/// release, and the Cursor desktop product version (`product.json` / `vscode.env.appName`) at the latest Cursor
/// Linux arm64 build, so extensions whose `engines.vscode` asks for a recent VS Code *and* extensions that check
/// a Cursor product version (3.x) accept the host.
/// Both come from public update APIs and are written to `<extensions>/.state/vscode-release.json`, which `host.js`
/// reads when it starts. Checked at launch and then at most once a day (or from the Extensions sheet).
@MainActor
final class ExtensionEnvironmentUpdater: ObservableObject {
    static let shared = ExtensionEnvironmentUpdater()

    @Published private(set) var version: String
    @Published private(set) var cursorVersion: String
    @Published private(set) var lastChecked: Date?
    @Published private(set) var message = ""
    @Published private(set) var checking = false

    private static let checkedKey = "3012.ext.vscodeRelease.checkedAt"
    private static let interval: TimeInterval = 24 * 3600
    static let fallbackVersion = "1.105.0"

    private init() {
        let stored = Self.storedRelease()
        version = stored?["version"] as? String ?? Self.fallbackVersion
        cursorVersion = stored?["cursorVersion"] as? String ?? ""
        let stamp = UserDefaults.standard.double(forKey: Self.checkedKey)
        lastChecked = stamp > 0 ? Date(timeIntervalSince1970: stamp) : nil
    }

    static var releaseFile: URL {
        ExtensionPaths.root.appendingPathComponent(".state/vscode-release.json")
    }

    private static func storedRelease() -> [String: Any]? {
        guard let data = try? Data(contentsOf: releaseFile) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Called at launch: refreshes when the last check is older than a day. True when the version changed.
    func refreshIfStaleChanged() async -> Bool {
        if let lastChecked, Date().timeIntervalSince(lastChecked) < Self.interval,
           FileManager.default.fileExists(atPath: Self.releaseFile.path) { return false }
        return await refresh()
    }

    /// Returns true when the reported VS Code API or Cursor product version changed (running hosts should restart).
    @discardableResult
    func refresh() async -> Bool {
        guard !checking else { return false }
        checking = true
        defer { checking = false }

        var product = version
        var commit = "cityiscoding"
        var date = "2026-01-01T00:00:00.000Z"
        var vscodeOk = false
        if let url = URL(string: "https://update.code.visualstudio.com/api/update/darwin-universal/stable/latest") {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200,
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let ver = json["productVersion"] as? String ?? json["name"] as? String,
                   ver.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil {
                    product = ver
                    commit = json["version"] as? String ?? commit
                    if let ms = json["timestamp"] as? Double {
                        let formatter = ISO8601DateFormatter()
                        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                        date = formatter.string(from: Date(timeIntervalSince1970: ms / 1000))
                    }
                    vscodeOk = true
                }
            } catch {
                message = "Không kiểm tra được bản VS Code mới nhất: \(error.localizedDescription)"
            }
        }

        var cursorVer = cursorVersion
        var cursorCommit = Self.storedRelease()?["cursorCommit"] as? String ?? ""
        var cursorOk = false
        if let url = URL(string: "https://www.cursor.com/api/download?platform=linux-arm64&releaseTrack=stable") {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("Mozilla/5.0 Cityiscoding", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200,
                   let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let ver = json["version"] as? String,
                   ver.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil {
                    cursorVer = ver
                    cursorCommit = json["commitSha"] as? String ?? cursorCommit
                    cursorOk = true
                }
            } catch {
                if message.isEmpty {
                    message = "Không kiểm tra được bản Cursor Linux mới nhất: \(error.localizedDescription)"
                }
            }
        }

        if !vscodeOk && !cursorOk {
            if message.isEmpty { message = "Không đọc được phiên bản VS Code / Cursor mới nhất." }
            return false
        }

        var release: [String: Any] = ["version": product, "commit": commit, "date": date]
        if !cursorVer.isEmpty { release["cursorVersion"] = cursorVer }
        if !cursorCommit.isEmpty { release["cursorCommit"] = cursorCommit }
        let file = Self.releaseFile
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let out = try? JSONSerialization.data(withJSONObject: release, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: file, options: .atomic)
        }
        let changed = product != version || cursorVer != cursorVersion
        version = product
        cursorVersion = cursorVer
        let now = Date()
        lastChecked = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.checkedKey)
        var parts: [String] = []
        if vscodeOk { parts.append("VS Code \(product)") }
        if cursorOk { parts.append("Cursor \(cursorVer) (linux-arm64)") }
        message = changed
            ? "Môi trường extension cập nhật: " + parts.joined(separator: ", ") + "."
            : "Môi trường extension đã ở " + parts.joined(separator: ", ") + " (mới nhất)."
        return changed
    }
}
