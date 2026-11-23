import Foundation
import ZIPFoundation

public struct ExtensionCommand: Codable, Equatable, Identifiable {
    public var id: String
    public var title: String
}

public struct InstalledExtension: Codable, Identifiable, Equatable {
    public var id: String
    public var directoryName: String
    public var publisher: String
    public var name: String
    public var displayName: String
    public var version: String
    public var description: String
    public var enabled: Bool
    /// Has a `main` entry, i.e. code that can run in the Alpine extension host.
    public var hasMain: Bool
    public var commands: [ExtensionCommand]
    public var themeIDs: [String]
    public var snippetIDs: [String]
    public var languageCount: Int
    public var installedAt: Date
}

public enum ExtensionPaths {
    /// Application Support/3012/extensions, mounted inside Alpine at /opt/3012-ext.
    public static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("3012/extensions", isDirectory: true)
    }
    public static var hostDirectory: URL { root.appendingPathComponent(".host", isDirectory: true) }
    public static let guestMount = "/opt/3012-ext"
}

/// Installs `.vsix` packages and applies what they contribute:
///  - themes and snippets are registered natively in the editor;
///  - extension code (`main`) runs in a Node.js host inside the Alpine terminal, so it sees /workspace.
@MainActor
public final class ExtensionManagerService: ObservableObject {
    @Published public private(set) var installed: [InstalledExtension] = []
    @Published public var message: String = ""
    @Published public private(set) var isBusy = false
    @Published public private(set) var runningCommandID: String?
    @Published public private(set) var hostLog: [String] = []

    /// Called after a host command changed files in the workspace (so the app can refresh tabs/tree).
    public var onFilesChanged: (() -> Void)?

    private static let indexKey = "3012.extensions.index.v1"

    public init() {
        if let data = UserDefaults.standard.data(forKey: Self.indexKey),
           let decoded = try? JSONDecoder().decode([InstalledExtension].self, from: data) {
            installed = decoded
        }
        ensureHostScript()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(installed) {
            UserDefaults.standard.set(data, forKey: Self.indexKey)
        }
    }

    /// Writes the extension host script next to the extensions (the folder Alpine mounts).
    public func ensureHostScript() {
        let fm = FileManager.default
        try? fm.createDirectory(at: ExtensionPaths.hostDirectory, withIntermediateDirectories: true)
        let file = ExtensionPaths.hostDirectory.appendingPathComponent("host.js")
        try? ExtensionHostScript.source.write(to: file, atomically: true, encoding: .utf8)
        var root = ExtensionPaths.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    // MARK: - Install

    public func installVSIX(from url: URL, store: ExtensionStoreService, preferences: EditorPreferences) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("vsix_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            message = "Đang giải nén \(url.lastPathComponent)…"
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try FileManager.default.unzipItem(at: url, to: staging)
            }.value

            var extRoot = staging.appendingPathComponent("extension", isDirectory: true)
            if !fm.fileExists(atPath: extRoot.appendingPathComponent("package.json").path) {
                extRoot = staging
            }
            guard let raw = try? Data(contentsOf: extRoot.appendingPathComponent("package.json")),
                  let cleaned = ExtensionStoreService.stripJSONComments(from: raw),
                  let pkg = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any],
                  let name = pkg["name"] as? String, !name.isEmpty else {
                message = "Gói .vsix không hợp lệ: thiếu extension/package.json."
                return
            }
            let nls = Self.loadNLS(at: extRoot)
            let publisher = (pkg["publisher"] as? String) ?? "local"
            let id = "\(publisher).\(name)".lowercased()
            guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else {
                message = "Tên extension chứa ký tự không an toàn: \(id)"
                return
            }
            let displayName = Self.localize(pkg["displayName"] as? String, nls: nls) ?? name
            let version = (pkg["version"] as? String) ?? "0.0.0"

            if let old = installed.first(where: { $0.id == id }) {
                removeContributions(of: old, store: store, preferences: preferences)
            }
            try? fm.createDirectory(at: ExtensionPaths.root, withIntermediateDirectories: true)
            let dest = ExtensionPaths.root.appendingPathComponent(id, isDirectory: true)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: extRoot, to: dest)

            let previousTheme = preferences.selectedThemeID
            let imported = store.importContributions(extRoot: dest, pkg: pkg, displayName: displayName, preferences: preferences)
            // A freshly installed theme becomes active (same as the Open VSX flow); keep the old one if none was added.
            if imported.themeIDs.isEmpty { preferences.selectedThemeID = previousTheme }

            let contributes = (pkg["contributes"] as? [String: Any]) ?? [:]
            let commands = ((contributes["commands"] as? [[String: Any]]) ?? []).compactMap { entry -> ExtensionCommand? in
                guard let command = entry["command"] as? String else { return nil }
                let title = Self.localize(entry["title"] as? String, nls: nls) ?? command
                return ExtensionCommand(id: command, title: title)
            }
            let record = InstalledExtension(
                id: id,
                directoryName: id,
                publisher: publisher,
                name: name,
                displayName: displayName,
                version: version,
                description: Self.localize(pkg["description"] as? String, nls: nls) ?? "",
                enabled: true,
                hasMain: pkg["main"] is String,
                commands: commands,
                themeIDs: imported.themeIDs,
                snippetIDs: imported.snippetIDs,
                languageCount: (contributes["languages"] as? [Any])?.count ?? 0,
                installedAt: Date()
            )
            installed.removeAll { $0.id == id }
            installed.insert(record, at: 0)
            persist()
            var parts: [String] = []
            if imported.themes > 0 { parts.append("\(imported.themes) theme") }
            if imported.snippets > 0 { parts.append("\(imported.snippets) snippet") }
            if !commands.isEmpty { parts.append("\(commands.count) lệnh") }
            message = "Đã cài \(displayName) \(version)" + (parts.isEmpty ? "." : ": " + parts.joined(separator: ", ") + ".")
        } catch {
            message = "Lỗi cài .vsix: \(error.localizedDescription)"
        }
    }

    // MARK: - Enable / disable / remove

    public func setEnabled(_ enabled: Bool, id: String, store: ExtensionStoreService, preferences: EditorPreferences) {
        guard let idx = installed.firstIndex(where: { $0.id == id }), installed[idx].enabled != enabled else { return }
        var ext = installed[idx]
        if enabled {
            let dir = ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true)
            if let data = try? Data(contentsOf: dir.appendingPathComponent("package.json")),
               let cleaned = ExtensionStoreService.stripJSONComments(from: data),
               let pkg = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] {
                let previousTheme = preferences.selectedThemeID
                let imported = store.importContributions(extRoot: dir, pkg: pkg, displayName: ext.displayName, preferences: preferences)
                preferences.selectedThemeID = previousTheme
                ext.themeIDs = imported.themeIDs
                ext.snippetIDs = imported.snippetIDs
            }
        } else {
            removeContributions(of: ext, store: store, preferences: preferences)
            ext.themeIDs = []
            ext.snippetIDs = []
        }
        ext.enabled = enabled
        installed[idx] = ext
        persist()
        message = enabled ? "Đã bật \(ext.displayName)." : "Đã tắt \(ext.displayName)."
    }

    public func uninstall(id: String, store: ExtensionStoreService, preferences: EditorPreferences) {
        guard let ext = installed.first(where: { $0.id == id }) else { return }
        removeContributions(of: ext, store: store, preferences: preferences)
        let fm = FileManager.default
        try? fm.removeItem(at: ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true))
        let stateDir = ExtensionPaths.root.appendingPathComponent(".state", isDirectory: true)
        for suffix in [".global.json", ".workspace.json"] {
            try? fm.removeItem(at: stateDir.appendingPathComponent(ext.id + suffix))
        }
        installed.removeAll { $0.id == id }
        persist()
        message = "Đã gỡ \(ext.displayName)."
    }

    private func removeContributions(of ext: InstalledExtension, store: ExtensionStoreService, preferences: EditorPreferences) {
        let themeIDs = Set(ext.themeIDs)
        if !themeIDs.isEmpty {
            preferences.customThemes.removeAll { themeIDs.contains($0.id) }
        }
        store.removeSnippets(withIDs: ext.snippetIDs)
    }

    // MARK: - Run extension code in the Alpine host

    /// Runs one contributed command of an extension in Node.js inside Alpine.
    public func runCommand(_ command: ExtensionCommand, of ext: InstalledExtension, activeFile: URL?, workspaceRoot: URL) async {
        guard runningCommandID == nil else { return }
        let alpine = AlpineRuntimeService.shared
        guard alpine.isAvailable else {
            message = "Cần terminal Alpine để chạy mã extension (bản build này không kèm rootfs)."
            return
        }
        guard ext.hasMain, ext.enabled else {
            message = "Extension này chỉ khai báo theme/snippet, không có mã để chạy."
            return
        }
        ensureHostScript()
        runningCommandID = command.id
        log("▶ \(ext.displayName): \(command.title)")
        let ws = alpine.guestPath(for: workspaceRoot)
        var shell = "command -v node >/dev/null 2>&1 || { echo 'Đang cài nodejs…' >&2; apk add --no-cache nodejs >&2; }; "
        shell += "node \(ExtensionPaths.guestMount)/.host/host.js --ext \(ExtensionPaths.guestMount)/\(ext.directoryName)"
        shell += " --workspace \(SSHWorkspaceService.shellQuote(ws)) --command \(SSHWorkspaceService.shellQuote(command.id))"
        if let file = activeFile {
            shell += " --file \(SSHWorkspaceService.shellQuote(alpine.guestPath(for: file)))"
        }
        let result = await alpine.exec(shell, cwd: ws, timeout: 300, maxBytes: 256 * 1024)
        var changedFiles = false
        var sawDone = false
        for line in result.output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard trimmed.hasPrefix("@@3012 "),
                  let data = trimmed.dropFirst(7).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else {
                log(trimmed)
                continue
            }
            switch type {
            case "info": log("ℹ︎ " + (event["message"] as? String ?? ""))
            case "warn": log("⚠︎ " + (event["message"] as? String ?? ""))
            case "error": log("✖︎ " + (event["message"] as? String ?? ""))
            case "note": log("· " + (event["message"] as? String ?? ""))
            case "output": log("[\(event["channel"] as? String ?? "output")] " + (event["text"] as? String ?? "").trimmingCharacters(in: .newlines))
            case "result": log("= " + (event["value"] as? String ?? ""))
            case "terminal": log("$ " + (event["text"] as? String ?? ""))
            case "openExternal": log("↗ " + (event["url"] as? String ?? ""))
            case "fileChanged": changedFiles = true
            case "done": sawDone = true
            default: break
            }
        }
        if result.timedOut { log("✖︎ Quá thời gian chờ (300s).") }
        else if !sawDone { log("✖︎ Host kết thúc bất thường (exit \(result.exitCode)). node/emulator có thể không hỗ trợ extension này.") }
        runningCommandID = nil
        if changedFiles { onFilesChanged?() }
    }

    private func log(_ text: String) {
        hostLog.append(text)
        if hostLog.count > 200 { hostLog.removeFirst(hostLog.count - 200) }
    }

    public func clearLog() { hostLog.removeAll() }

    // MARK: - package.nls helpers

    private static func loadNLS(at root: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("package.nls.json")),
              let cleaned = ExtensionStoreService.stripJSONComments(from: data),
              let obj = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in obj {
            if let s = value as? String { out[key] = s }
            else if let dict = value as? [String: Any], let m = dict["message"] as? String { out[key] = m }
        }
        return out
    }

    /// Resolves `%key%` placeholders used by localized manifests.
    private static func localize(_ value: String?, nls: [String: String]) -> String? {
        guard let value else { return nil }
        if value.count > 2, value.hasPrefix("%"), value.hasSuffix("%") {
            return nls[String(value.dropFirst().dropLast())] ?? value
        }
        return value
    }
}
