import Foundation
import ZIPFoundation

public struct ExtensionCommand: Codable, Equatable, Identifiable {
    public var id: String
    public var title: String
}

/// A webview view contributed under `contributes.views` (type "webview"); the extension registers a provider for it.
public struct ExtensionWebviewView: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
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
    /// Optional so indexes saved by older builds still decode.
    public var webviewViews: [ExtensionWebviewView]?
    public var activationEvents: [String]?

    /// VS Code would activate this extension as soon as the editor starts (`*` / `onStartupFinished`).
    public var activatesOnStartup: Bool {
        (activationEvents ?? []).contains { $0 == "*" || $0 == "onStartupFinished" }
    }
}

public enum ExtensionPaths {
    /// Application Support/3012/extensions, mounted inside Alpine at /opt/3012-ext.
    public static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("3012/extensions", isDirectory: true)
    }
    public static var hostDirectory: URL { root.appendingPathComponent(".host", isDirectory: true) }
    /// Messages from the app to a running host (webview messages, commands) are dropped here as JSON files.
    public static var inboxRoot: URL { root.appendingPathComponent(".inbox", isDirectory: true) }
    public static let guestMount = "/opt/3012-ext"
}

/// A Node host process for one extension. It stays alive while the extension has webview tabs open and
/// receives messages through its inbox directory (the extension folder is shared with Alpine).
@MainActor
final class ExtensionHostSession {
    let id: String
    let extensionID: String
    let inbox: URL
    var process: AlpineProcess?
    var hostPanelIDs: Set<String> = []
    var sawDone = false
    var filesChanged = false
    var stopRequested = false
    var ended = false
    private var sequence = 0
    private var buffer: [UInt8] = []
    private var scanned = 0

    init(id: String, extensionID: String, inbox: URL) {
        self.id = id
        self.extensionID = extensionID
        self.inbox = inbox
    }

    /// Splits terminal output into lines (the pty turns "\n" into "\r\n") and hands each complete line over.
    func consume(_ bytes: [UInt8], onLine: (String) -> Void) {
        buffer.append(contentsOf: bytes)
        var start = 0
        var index = scanned
        while index < buffer.count {
            if buffer[index] == 0x0A {
                var end = index
                if end > start, buffer[end - 1] == 0x0D { end -= 1 }
                onLine(String(decoding: buffer[start..<end], as: UTF8.self))
                start = index + 1
            }
            index += 1
        }
        if start > 0 { buffer.removeSubrange(0..<start) }
        scanned = buffer.count
        // A runaway line without a newline must not grow without bound.
        if buffer.count > 64 * 1024 * 1024 {
            buffer.removeAll()
            scanned = 0
        }
    }

    /// Queues a message for the host. Written under a temporary name and renamed, so the host never sees half a file.
    func send(_ object: [String: Any]) {
        guard !ended, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        sequence += 1
        let name = String(format: "%08d", sequence)
        let temporary = inbox.appendingPathComponent(name + ".tmp")
        let final = inbox.appendingPathComponent(name + ".json")
        do {
            try data.write(to: temporary)
            try FileManager.default.moveItem(at: temporary, to: final)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }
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
    /// Progress text while the host is being prepared (checking / repairing Node.js in Alpine).
    @Published public private(set) var hostStatus: String = ""
    @Published public private(set) var hostLog: [String] = []

    /// Tabs opened by extensions (vscode.window.createWebviewPanel / webview views), shown in the editor tab bar.
    @Published public private(set) var webviewPanels: [ExtensionWebviewPanel] = []
    /// The webview tab currently shown instead of the code editor (nil = a file tab is shown).
    @Published public var activeWebviewPanelID: String?
    /// Extensions whose Node host is currently running.
    @Published public private(set) var runningHostIDs: Set<String> = []
    /// Extensions the user wants activated automatically after the app starts (off by default: it starts Node).
    @Published public private(set) var autostartIDs: Set<String> = []

    /// Called after a host command changed files in the workspace (so the app can refresh tabs/tree).
    public var onFilesChanged: (() -> Void)?

    private static let indexKey = "3012.extensions.index.v1"
    private static let autostartKey = "3012.extensions.autostart.v1"

    private var sessions: [String: ExtensionHostSession] = [:]
    private var startingIDs: Set<String> = []
    private var didAutostart = false
    private var filesChangedPending = false

    public var activeWebviewPanel: ExtensionWebviewPanel? {
        guard let id = activeWebviewPanelID else { return nil }
        return webviewPanels.first { $0.id == id }
    }

    public init() {
        if let data = UserDefaults.standard.data(forKey: Self.indexKey),
           let decoded = try? JSONDecoder().decode([InstalledExtension].self, from: data) {
            installed = decoded
        }
        if let ids = UserDefaults.standard.array(forKey: Self.autostartKey) as? [String] {
            autostartIDs = Set(ids)
        }
        // Hosts never survive an app restart, so any inbox left behind is stale.
        try? FileManager.default.removeItem(at: ExtensionPaths.inboxRoot)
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
            // A running host would keep using the files that are about to be replaced.
            stopHost(extensionID: id)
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
            // Webview views (e.g. sidebars of AI/preview extensions) are listed so they can be opened as tabs.
            var webviewViews: [ExtensionWebviewView] = []
            if let containers = contributes["views"] as? [String: Any] {
                for key in containers.keys.sorted() {
                    for entry in (containers[key] as? [[String: Any]]) ?? [] {
                        guard (entry["type"] as? String) == "webview", let viewID = entry["id"] as? String else { continue }
                        let viewName = Self.localize(entry["name"] as? String, nls: nls) ?? viewID
                        webviewViews.append(ExtensionWebviewView(id: viewID, name: viewName))
                    }
                }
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
                installedAt: Date(),
                webviewViews: webviewViews.isEmpty ? nil : webviewViews,
                activationEvents: pkg["activationEvents"] as? [String]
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
            stopHost(extensionID: ext.id)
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
        stopHost(extensionID: ext.id)
        setAutostart(false, id: ext.id)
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
    /// If the extension's host is already running (it has tabs open) the command is sent to that host instead.
    public func runCommand(_ command: ExtensionCommand, of ext: InstalledExtension, activeFile: URL?, workspaceRoot: URL) async {
        guard runningCommandID == nil else { return }
        await startHost(ext: ext, command: command, viewID: nil, activeFile: activeFile, workspaceRoot: workspaceRoot, linger: 0)
    }

    /// Activates the extension the way VS Code does (runs `activate()`); any tab it opens appears in the tab bar.
    /// `interactive == false` (automatic start at launch) never downloads anything: it only runs when Node already works.
    public func activate(_ ext: InstalledExtension, activeFile: URL?, workspaceRoot: URL, linger: Int = 6, interactive: Bool = true) async {
        guard runningCommandID == nil else { return }
        await startHost(ext: ext, command: nil, viewID: nil, activeFile: activeFile, workspaceRoot: workspaceRoot, linger: linger, interactive: interactive)
    }

    /// Opens a contributed webview view (a sidebar/panel webview in VS Code) as a tab.
    public func openView(_ view: ExtensionWebviewView, of ext: InstalledExtension, activeFile: URL?, workspaceRoot: URL) async {
        guard runningCommandID == nil else { return }
        await startHost(ext: ext, command: nil, viewID: view.id, activeFile: activeFile, workspaceRoot: workspaceRoot, linger: 0)
    }

    public func isHostRunning(_ extensionID: String) -> Bool { runningHostIDs.contains(extensionID) }

    private func startHost(
        ext: InstalledExtension,
        command: ExtensionCommand?,
        viewID: String?,
        activeFile: URL?,
        workspaceRoot: URL,
        linger: Int,
        interactive: Bool = true
    ) async {
        let alpine = AlpineRuntimeService.shared
        guard alpine.isAvailable else {
            message = "Cần terminal Alpine để chạy mã extension (bản build này không kèm rootfs)."
            return
        }
        guard ext.hasMain, ext.enabled else {
            message = "Extension này chỉ khai báo theme/snippet, không có mã để chạy."
            return
        }
        if let running = sessions[ext.id], !running.ended {
            if let command {
                running.send(["type": "command", "id": command.id])
                log("▶ \(ext.displayName): \(command.title)")
            } else if let viewID {
                running.send(["type": "openView", "view": viewID])
                log("▶ \(ext.displayName): mở view \(viewID)")
            } else {
                message = "\(ext.displayName) đang chạy."
            }
            return
        }
        guard !startingIDs.contains(ext.id) else { return }
        startingIDs.insert(ext.id)
        defer { startingIDs.remove(ext.id) }
        guard await alpine.prepare() else {
            message = "Không khởi động được Alpine."
            return
        }

        // Alpine 3.19's Node dies with SIGILL (exit 132) in iSH: make sure a working build is installed first.
        runningCommandID = command?.id ?? viewID ?? "activate"
        hostStatus = "Đang kiểm tra Node.js trong Alpine…"
        log("· Kiểm tra Node.js trong Alpine…")
        let nodeOK = await AlpineNodeCompat.shared.ensureNode(userInitiated: interactive, allowInstall: interactive)
        hostStatus = ""
        guard nodeOK else {
            if sessions.isEmpty { runningCommandID = nil }
            let reason = AlpineNodeCompat.shared.summary
            if interactive {
                message = "Node.js không chạy được trong Alpine: \(reason)"
                log("✖︎ Node.js: \(reason)")
            } else {
                log("· Bỏ qua tự kích hoạt: Node.js chưa sẵn sàng (\(reason)). Mở Extensions → Kích hoạt để app tự sửa.")
            }
            return
        }

        ensureHostScript()
        let fm = FileManager.default
        let sessionID = String(UUID().uuidString.prefix(8)).lowercased()
        let inbox = ExtensionPaths.inboxRoot.appendingPathComponent(sessionID, isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let session = ExtensionHostSession(id: sessionID, extensionID: ext.id, inbox: inbox)

        let ws = alpine.guestPath(for: workspaceRoot)
        var shell = "exec node \(ExtensionPaths.guestMount)/.host/host.js --ext \(ExtensionPaths.guestMount)/\(ext.directoryName)"
        shell += " --workspace \(SSHWorkspaceService.shellQuote(ws))"
        shell += " --inbox \(ExtensionPaths.guestMount)/.inbox/\(sessionID)"
        if let command { shell += " --command \(SSHWorkspaceService.shellQuote(command.id))" }
        if let viewID { shell += " --view \(SSHWorkspaceService.shellQuote(viewID))" }
        if linger > 0 { shell += " --linger \(linger)" }
        if let file = activeFile {
            shell += " --file \(SSHWorkspaceService.shellQuote(alpine.guestPath(for: file)))"
        }

        guard let process = alpine.startProcess(
            program: "/bin/sh",
            arguments: ["-c", shell],
            environment: ["TERM": "dumb", "NO_COLOR": "1", "CI": "1"],
            cwd: ws,
            cols: 200,
            rows: 50
        ) else {
            message = "Không chạy được tiến trình Alpine cho extension."
            try? fm.removeItem(at: inbox)
            return
        }
        session.process = process
        sessions[ext.id] = session
        runningHostIDs.insert(ext.id)
        runningCommandID = command?.id ?? viewID ?? "activate"
        if let command {
            log("▶ \(ext.displayName): \(command.title)")
        } else if let viewID {
            log("▶ \(ext.displayName): mở view \(viewID)")
        } else {
            log("▶ \(ext.displayName): kích hoạt")
        }

        process.onOutput = { [weak self, weak session] bytes in
            guard let self, let session else { return }
            session.consume(bytes) { line in
                self.handleHostLine(line, session: session, ext: ext)
            }
        }
        process.onExit = { [weak self, weak session] status in
            guard let self, let session else { return }
            self.hostExited(session: session, ext: ext, status: status)
        }
        // A host that is never closed must not live forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12 * 3600) { [weak process] in
            process?.signal(9)
        }
    }

    private func pathMap() -> ExtensionGuestPathMap {
        ExtensionGuestPathMap(extensionRoot: ExtensionPaths.root, workspaceRoot: AlpineRuntimeService.shared.workspaceHostDirectory)
    }

    private func panel(in session: ExtensionHostSession, event: [String: Any]) -> ExtensionWebviewPanel? {
        guard let hostPanel = event["panel"] as? String else { return nil }
        return webviewPanels.first { $0.sessionID == session.id && $0.hostPanelID == hostPanel }
    }

    /// One `@@3012 {json}` line (or plain output) from the host.
    private func handleHostLine(_ raw: String, session: ExtensionHostSession, ext: InstalledExtension) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        guard trimmed.hasPrefix("@@3012 "),
              let data = trimmed.dropFirst(7).data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else {
            log(trimmed)
            return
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
        case "fileChanged":
            session.filesChanged = true
            scheduleFilesChanged()
        case "done": session.sawDone = true
        case "idle":
            // The host stays alive for its tabs; the command itself has finished.
            runningCommandID = nil
        case "webviewViewRegistered":
            log("· view webview đã đăng ký: " + (event["viewType"] as? String ?? ""))
        case "webviewCreate":
            guard let hostPanel = event["panel"] as? String else { break }
            let title = (event["title"] as? String) ?? ext.displayName
            let created = ExtensionWebviewPanel(
                sessionID: session.id,
                hostPanelID: hostPanel,
                extensionID: ext.id,
                extensionName: ext.displayName,
                viewType: (event["viewType"] as? String) ?? "",
                title: title,
                map: pathMap()
            )
            created.controller.onMessage = { [weak session] data in
                session?.send(["type": "message", "panel": hostPanel, "data": data])
            }
            created.controller.onCommand = { [weak session] commandID, args in
                session?.send(["type": "command", "id": commandID, "args": args])
            }
            created.controller.onLog = { [weak self] line in
                self?.log("[\(title)] \(line)")
            }
            session.hostPanelIDs.insert(hostPanel)
            webviewPanels.append(created)
            activeWebviewPanelID = created.id
            runningCommandID = nil
            log("🗔 \(ext.displayName): mở tab “\(title)”")
        case "webviewHtml":
            if let target = panel(in: session, event: event), let html = event["html"] as? String {
                target.controller.loadHTML(html)
            }
        case "webviewPost":
            if let target = panel(in: session, event: event) {
                target.controller.deliver(event["data"] ?? NSNull())
            }
        case "webviewTitle":
            if let target = panel(in: session, event: event), let title = event["title"] as? String {
                target.title = title
            }
        case "webviewReveal":
            if let target = panel(in: session, event: event) { activeWebviewPanelID = target.id }
        case "webviewDispose":
            if let target = panel(in: session, event: event) {
                session.hostPanelIDs.remove(target.hostPanelID)
                removePanel(target)
            }
        default:
            break
        }
    }

    private func hostExited(session: ExtensionHostSession, ext: InstalledExtension, status: Int32) {
        session.ended = true
        if sessions[ext.id] === session { sessions[ext.id] = nil }
        runningHostIDs.remove(ext.id)
        if sessions.isEmpty { runningCommandID = nil }
        for target in webviewPanels where target.sessionID == session.id { target.hostEnded = true }
        try? FileManager.default.removeItem(at: session.inbox)
        let code = (status & 0x7f) != 0 ? 128 + (status & 0x7f) : (status >> 8)
        if !session.sawDone && !session.stopRequested {
            if code == 132 || code == 139 {
                // SIGILL / SIGSEGV: the emulator killed node. Test it again (and repair) on the next start.
                AlpineNodeCompat.shared.invalidate()
                log("✖︎ Node bị emulator dừng đột ngột (exit \(code)). Đã đánh dấu để kiểm tra lại Node.js — bấm Kích hoạt lần nữa để app tự sửa.")
            } else {
                log("✖︎ Host kết thúc bất thường (exit \(code)). node/emulator có thể không hỗ trợ extension này.")
            }
        }
        if session.filesChanged { onFilesChanged?() }
    }

    /// Several extensions can write many files; refresh the tree at most once a second.
    private func scheduleFilesChanged() {
        guard !filesChangedPending else { return }
        filesChangedPending = true
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self.filesChangedPending = false
            self.onFilesChanged?()
        }
    }

    // MARK: - Webview tabs

    private func removePanel(_ target: ExtensionWebviewPanel) {
        target.controller.teardown()
        webviewPanels.removeAll { $0.id == target.id }
        if activeWebviewPanelID == target.id { activeWebviewPanelID = nil }
    }

    /// The user closed the tab: tell the extension, and stop its host once no tab is left.
    public func closeWebviewPanel(id: String) {
        guard let target = webviewPanels.first(where: { $0.id == id }) else { return }
        let session = sessions.values.first { $0.id == target.sessionID }
        removePanel(target)
        guard let session else { return }
        session.hostPanelIDs.remove(target.hostPanelID)
        session.send(["type": "closed", "panel": target.hostPanelID])
        if session.hostPanelIDs.isEmpty { stopSession(session) }
    }

    private func stopSession(_ session: ExtensionHostSession) {
        guard !session.ended, !session.stopRequested else { return }
        session.stopRequested = true
        session.send(["type": "stop"])
        // If the host does not leave on its own (emulator hiccup), end it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak process = session.process] in
            process?.signal(9)
        }
    }

    /// Closes every tab of the extension and stops its host.
    public func stopHost(extensionID: String) {
        for target in webviewPanels where target.extensionID == extensionID { removePanel(target) }
        if let session = sessions[extensionID] { stopSession(session) }
    }

    public func stopAllHosts() {
        for target in webviewPanels { removePanel(target) }
        for session in sessions.values { stopSession(session) }
    }

    // MARK: - Auto activation

    public func isAutostart(_ id: String) -> Bool { autostartIDs.contains(id) }

    public func setAutostart(_ on: Bool, id: String) {
        if on { autostartIDs.insert(id) } else { autostartIDs.remove(id) }
        UserDefaults.standard.set(Array(autostartIDs).sorted(), forKey: Self.autostartKey)
    }

    /// Activates the extensions marked "auto-activate", one after another (once per launch).
    public func autostartMarkedExtensions(activeFile: URL?, workspaceRoot: URL) async {
        guard !didAutostart else { return }
        didAutostart = true
        for ext in installed where ext.enabled && ext.hasMain && autostartIDs.contains(ext.id) {
            var waited = 0
            while runningCommandID != nil, waited < 40 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            await activate(ext, activeFile: activeFile, workspaceRoot: workspaceRoot, linger: 10, interactive: false)
        }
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
