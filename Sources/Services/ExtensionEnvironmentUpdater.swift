import Foundation

/// Keeps the VS Code API level that the extension host reports (`vscode.version`, `product.json` in appRoot) at the
/// latest stable VS Code release, so extensions whose `engines.vscode` asks for a recent VS Code accept the host.
/// The release comes from VS Code's public update service and is written to `<extensions>/.state/vscode-release.json`,
/// which `host.js` reads when it starts. Checked at launch and then at most once a day (or from the Extensions sheet).
///
/// This is the VS Code API level only. Cityiscoding does not pretend to be Cursor (or any other desktop editor): it
/// has no Cursor version, workbench files or license state, so extensions that patch or unlock a desktop editor are
/// still told why they cannot run.
@MainActor
final class ExtensionEnvironmentUpdater: ObservableObject {
    static let shared = ExtensionEnvironmentUpdater()

    @Published private(set) var version: String
    @Published private(set) var lastChecked: Date?
    @Published private(set) var message = ""
    @Published private(set) var checking = false

    private static let checkedKey = "3012.ext.vscodeRelease.checkedAt"
    private static let interval: TimeInterval = 24 * 3600
    static let fallbackVersion = "1.105.0"

    private init() {
        version = Self.storedRelease()?["version"] as? String ?? Self.fallbackVersion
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

    /// Returns true when the reported version changed (running hosts should be restarted to pick it up).
    @discardableResult
    func refresh() async -> Bool {
        guard !checking else { return false }
        checking = true
        defer { checking = false }
        guard let url = URL(string: "https://update.code.visualstudio.com/api/update/darwin-universal/stable/latest") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let product = json["productVersion"] as? String ?? json["name"] as? String,
                  product.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else {
                message = "Không đọc được phiên bản VS Code mới nhất."
                return false
            }
            let commit = json["version"] as? String ?? "cityiscoding"
            var date = "2026-01-01T00:00:00.000Z"
            if let ms = json["timestamp"] as? Double {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                date = formatter.string(from: Date(timeIntervalSince1970: ms / 1000))
            }
            let release: [String: Any] = ["version": product, "commit": commit, "date": date]
            let file = Self.releaseFile
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let out = try? JSONSerialization.data(withJSONObject: release, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: file, options: .atomic)
            }
            let changed = product != version
            version = product
            let now = Date()
            lastChecked = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.checkedKey)
            message = changed ? "Môi trường extension cập nhật lên VS Code \(product)." : "Môi trường extension đã ở VS Code \(product) (mới nhất)."
            return changed
        } catch {
            message = "Không kiểm tra được bản VS Code mới nhất: \(error.localizedDescription)"
            return false
        }
    }
}
