import Foundation
import UIKit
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
    /// Vendors from `contributes.languageModelChatProviders` (or registered at runtime): models offered to the agent.
    public var modelVendors: [String]?
    /// vendor -> command that manages the provider (usually "enter / change API key").
    public var modelManagementCommands: [String: String]?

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
    /// A command / activation started by the user is still running (the UI shows "Running…").
    var busy = true
    /// Started to serve language models (`--serve`): stays alive without tabs.
    var serve = false
    /// Language model vendors the extension registered in this host.
    var vendors: Set<String> = []
    /// Tree views the extension registered in this host (registerTreeDataProvider / createTreeView).
    var treeViews: Set<String> = []
    var activeFile: URL?
    var workspaceRoot: URL?
    var startedAt = Date()
    /// Last lines the host printed outside the @@3012 protocol (node errors), read when it exits abnormally.
    var rawTail: [String] = []
    /// How to start this host again after an automatic repair.
    var relaunch: (() -> Void)?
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
    /// An extension asked to show a file (`window.showTextDocument` / `vscode.open`).
    public var onOpenFile: ((URL) -> Void)?
    /// Language model providers registered by extensions (bridged into the agent as providers).
    @Published public private(set) var modelProviders: [ExtensionModelProvider] = []
    /// Accounts reported by `vscode.authentication` (email / label of the current session).
    @Published public private(set) var authAccounts: [ExtensionAuthAccount] = []
    /// Extension whose settings an extension asked to open (`workbench.action.openSettings`).
    @Published public var settingsRequestID: String?
    /// The app-wide instance (owned by `CityiscodingApp`), used by the agent's provider client.
    public private(set) static weak var current: ExtensionManagerService?

    private static let indexKey = "3012.extensions.index.v1"
    private static let autostartKey = "3012.extensions.autostart.v1"

    private var sessions: [String: ExtensionHostSession] = [:]
    private var startingIDs: Set<String> = []
    private var promptChain: Task<Void, Never>?
    private var lmStreams: [String: (sessionID: String, continuation: AsyncThrowingStream<String, Error>.Continuation)] = [:]
    private var modelsVersion: [String: Int] = [:]
    private var lastModelSig: [String: String] = [:]
    private var modelRefreshTask: Task<Void, Never>?
    private var lastWorkspaceRoot: URL?
    private var lastActiveFile: URL?
    private var workbenchRelaunchQueued = false
    /// Last automatic repair per extension (one retry per two minutes, so a broken extension cannot loop).
    var autoRepairs: [String: Date] = [:]
    /// System needs (programs, libraries, glibc, Python modules) already handled per extension in this app run.
    var systemNeedsTried: [String: Set<ExtensionSystemNeed>] = [:]
    var systemNeedsPending: [String: [ExtensionSystemNeed]] = [:]
    var systemNeedsInFlight: Set<String> = []
    private var didAutostart = false
    private var filesChangedPending = false
    fileprivate var treeRequests: [String: (sessionID: String, continuation: CheckedContinuation<ExtensionTreePage, Error>)] = [:]

    /// Native tree views: bump per "<extension>/<view>" when the extension fires onDidChangeTreeData.
    @Published public private(set) var treeVersions: [String: Int] = [:]
    @Published public private(set) var treeMeta: [String: ExtensionTreeMeta] = [:]
    /// Status bar items extensions show (VS Code's status bar), keyed by session + item id.
    @Published public private(set) var statusItems: [ExtensionStatusItem] = []
    /// `setContext` keys per extension, used to evaluate `when` clauses of contributed menus.
    @Published public private(set) var contextKeys: [String: [String: String]] = [:]

    public var activeWebviewPanel: ExtensionWebviewPanel? {
        guard let id = activeWebviewPanelID else { return nil }
        return webviewPanels.first { $0.id == id }
    }

    public init() {
        let started = Date()
        defer { LaunchTiming.step("extensions", since: started) }
        if let data = UserDefaults.standard.data(forKey: Self.indexKey),
           let decoded = try? JSONDecoder().decode([InstalledExtension].self, from: data) {
            installed = decoded
        }
        if let ids = UserDefaults.standard.array(forKey: Self.autostartKey) as? [String] {
            autostartIDs = Set(ids)
        }
        // Hosts never survive an app restart, so any inbox left behind is stale.
        try? FileManager.default.removeItem(at: ExtensionPaths.inboxRoot)
        // Off the main thread: the layout check reads the workbench files (megabytes once the official build is
        // extracted) and this runs while the first screen is built. Starting a host writes them again first.
        DispatchQueue.global(qos: .utility).async { Self.writeHostFiles() }
        Self.current = self
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(installed) {
            UserDefaults.standard.set(data, forKey: Self.indexKey)
        }
    }

    /// Writes the extension host script next to the extensions (the folder Alpine mounts).
    public func ensureHostScript() {
        Self.writeHostFiles()
    }

    private nonisolated static func writeHostFiles() {
        let fm = FileManager.default
        try? fm.createDirectory(at: ExtensionPaths.hostDirectory, withIntermediateDirectories: true)
        let file = ExtensionPaths.hostDirectory.appendingPathComponent("host.js")
        try? ExtensionHostScript.source.write(to: file, atomically: true, encoding: .utf8)
        ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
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
            // A running host would keep using the files that are about to be replaced: stop it now and start the
            // new version right after the install (no app restart needed).
            let relaunch = sessions[id].flatMap { $0.ended ? nil : $0 }.map { (serve: $0.serve || !$0.vendors.isEmpty, file: $0.activeFile, root: $0.workspaceRoot) }
            stopHost(extensionID: id)
            if let previous = sessions[id] { await waitForExit(previous, seconds: 10) }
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
            var modelVendors: [String] = []
            var managementCommands: [String: String] = [:]
            for entry in (contributes["languageModelChatProviders"] as? [[String: Any]]) ?? [] {
                guard let vendor = entry["vendor"] as? String, !vendor.isEmpty else { continue }
                modelVendors.append(vendor)
                if let command = entry["managementCommand"] as? String { managementCommands[vendor] = command }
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
                activationEvents: pkg["activationEvents"] as? [String],
                modelVendors: modelVendors.isEmpty ? nil : modelVendors,
                modelManagementCommands: managementCommands.isEmpty ? nil : managementCommands
            )
            installed.removeAll { $0.id == id }
            installed.insert(record, at: 0)
            persist()
            var parts: [String] = []
            if imported.themes > 0 { parts.append("\(imported.themes) theme") }
            if imported.snippets > 0 { parts.append("\(imported.snippets) snippet") }
            if !commands.isEmpty { parts.append("\(commands.count) lệnh") }
            if !modelVendors.isEmpty { parts.append("model cho Agent") }
            message = "Đã cài \(displayName) \(version)" + (parts.isEmpty ? "." : ": " + parts.joined(separator: ", ") + ".")
            if let relaunch, record.hasMain {
                message += " Đã áp dụng ngay (khởi động lại extension, không cần mở lại app)."
                await startHost(ext: record, command: nil, viewID: nil, activeFile: relaunch.file,
                                workspaceRoot: relaunch.root ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                                linger: 6, serve: relaunch.serve)
            }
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
        interactive: Bool = true,
        serve: Bool = false
    ) async {
        AppDiagnosticLog.shared.record("extensions", "host start requested")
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
            if serve { running.serve = true }
            if let command {
                running.send(["type": "command", "id": command.id])
                log("▶ \(ext.displayName): \(command.title)")
            } else if let viewID {
                running.send(["type": "openView", "view": viewID])
                log("▶ \(ext.displayName): mở view \(viewID)")
            } else if !serve {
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
        // In the VM, Node comes from Alpine's own packages (a quick apk add); iSH needed a pinned build.
        let nodeOK = await AlpineNodeCompat.shared.ensureNode(userInitiated: interactive, allowInstall: interactive || alpine.usesVM)
        hostStatus = ""
        guard nodeOK else {
            recomputeBusy()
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
        if alpine.usesVM, !(await ensureGuestSees(ext)) {
            recomputeBusy()
            return
        }
        let fm = FileManager.default
        let sessionID = String(UUID().uuidString.prefix(8)).lowercased()
        let inbox = ExtensionPaths.inboxRoot.appendingPathComponent(sessionID, isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let session = ExtensionHostSession(id: sessionID, extensionID: ext.id, inbox: inbox)
        session.serve = serve
        session.activeFile = activeFile
        session.workspaceRoot = workspaceRoot
        lastWorkspaceRoot = workspaceRoot
        lastActiveFile = activeFile

        let ws = alpine.guestPath(for: workspaceRoot)
        var shell = "exec node \(ExtensionPaths.guestMount)/.host/host.js --ext \(ExtensionPaths.guestMount)/\(ext.directoryName)"
        shell += " --workspace \(SSHWorkspaceService.shellQuote(ws))"
        shell += " --inbox \(ExtensionPaths.guestMount)/.inbox/\(sessionID)"
        if let command { shell += " --command \(SSHWorkspaceService.shellQuote(command.id))" }
        if let viewID { shell += " --view \(SSHWorkspaceService.shellQuote(viewID))" }
        if linger > 0 { shell += " --linger \(linger)" }
        if serve { shell += " --serve" }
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
            recomputeBusy()
            return
        }
        session.process = process
        session.relaunch = { [weak self] in
            guard let self else { return }
            Task {
                await self.startHost(ext: ext, command: command, viewID: viewID, activeFile: activeFile,
                                     workspaceRoot: workspaceRoot, linger: linger, interactive: interactive, serve: serve)
            }
        }
        sessions[ext.id] = session
        runningHostIDs.insert(ext.id)
        runningCommandID = command?.id ?? viewID ?? "activate"
        if let command {
            log("▶ \(ext.displayName): \(command.title)")
        } else if let viewID {
            log("▶ \(ext.displayName): mở view \(viewID)")
        } else {
            log(serve ? "▶ \(ext.displayName): khởi động để cung cấp model cho Agent" : "▶ \(ext.displayName): kích hoạt")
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
        ExtensionGuestPathMap(extensionRoot: ExtensionPaths.root, workspaceRoot: AlpineRuntimeService.shared.workspaceHostDirectory,
                              homeRoot: AlpineRuntimeService.shared.usesVM ? VirtualMachineService.shared.linuxHomeDirectory : nil)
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
            session.rawTail.append(trimmed)
            if session.rawTail.count > 60 { session.rawTail.removeFirst(session.rawTail.count - 60) }
            log(trimmed)
            noteSystemNeeds(in: trimmed, session: session, ext: ext)
            return
        }
        switch type {
        case "info": log("ℹ︎ " + (event["message"] as? String ?? ""))
        case "warn":
            log("⚠︎ " + (event["message"] as? String ?? ""))
            noteSystemNeeds(in: event["message"] as? String ?? "", session: session, ext: ext)
        case "error":
            log("✖︎ " + (event["message"] as? String ?? ""))
            noteSystemNeeds(in: event["message"] as? String ?? "", session: session, ext: ext)
        case "note": log("· " + (event["message"] as? String ?? ""))
        case "output":
            log("[\(event["channel"] as? String ?? "output")] " + (event["text"] as? String ?? "").trimmingCharacters(in: .newlines))
            noteSystemNeeds(in: event["text"] as? String ?? "", session: session, ext: ext)
        case "result": log("= " + (event["value"] as? String ?? ""))
        case "terminal": log("$ " + (event["text"] as? String ?? ""))
        case "openExternal":
            let link = event["url"] as? String ?? ""
            log("↗ " + link)
            confirmOpenExternal(link, ext: ext)
        case "open":
            if let file = event["file"] as? String, let url = pathMap().hostURL(forGuestPath: file) {
                onOpenFile?(url)
            }
        case "openSettings":
            settingsRequestID = ext.id
            log("⚙︎ \(ext.displayName) muốn mở phần cài đặt — xem “Cài đặt” của extension trong màn Extensions.")
        case "progress":
            if event["done"] as? Bool == true {
                hostStatus = ""
            } else {
                let parts = [event["title"] as? String ?? "", event["message"] as? String ?? ""].filter { !$0.isEmpty }
                hostStatus = "\(ext.displayName): " + parts.joined(separator: " — ")
            }
        case "secretChanged":
            log("🔑 \(ext.displayName) đã lưu khoá “\(event["key"] as? String ?? "")”.")
        case "settingChanged":
            log("⚙︎ \(ext.displayName) đổi cài đặt \(event["key"] as? String ?? "").")
        case "uiRequest":
            noteSystemNeeds(in: event["message"] as? String ?? "", session: session, ext: ext)
            handlePrompt(event, session: session, ext: ext)
        case "reload":
            let reason = event["reason"] as? String ?? ""
            if reason == "healWorkbench" {
                // Self-heal: host appended a missing patch pattern; restart the extension host only (no app relaunch).
                let extID = ext.id
                log("↻ \(ext.displayName): đã tự thêm pattern workbench còn thiếu — khởi động lại extension.")
                Task { await self.reloadExtensions([extID]) }
            } else if reason == "workbenchPatched" {
                log("↻ \(ext.displayName) đã ghi workbench — áp dụng patch, khởi động lại host (không mở lại app).")
                Task {
                    ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
                    await self.reloadExtensions(nil)
                    self.refreshAllExtensionModels()
                }
            } else if reason == "accountSwitch" {
                log("↻ \(ext.displayName): đã đổi tài khoản — Reload Window, làm mới model.")
                Task {
                    ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
                    await self.reloadExtensions([ext.id])
                    self.refreshAllExtensionModels()
                }
            } else {
                log("↻ \(ext.displayName) yêu cầu tải lại — khởi động lại extension host, rồi làm mới account/model.")
                Task {
                    ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
                    await self.reloadExtensions(nil)
                    self.refreshAllExtensionModels()
                }
            }
        case "activated":
            if let vendors = event["lm"] as? [String], !vendors.isEmpty { noteVendors(vendors, ext: ext) }
            // The host is up: it can now take the account the user is signed in to. The account is read from
            // the guest's Cursor user-data, so this waits for the VM round trip.
            Task { @MainActor [weak self] in
                await self?.refreshGuestCursorAccount()
                guard let self, !session.ended else { return }
                self.pushKnownAccounts(to: session)
            }
        case "lmProvider":
            if let vendor = event["vendor"] as? String {
                session.vendors.insert(vendor)
                noteVendors([vendor], ext: ext)
            }
        case "authProvider":
            log("🔑 \(ext.displayName) đăng ký nhà cung cấp tài khoản “\(event["id"] as? String ?? "")”.")
        case "authChanged":
            let provider = event["provider"] as? String ?? ""
            let added = (event["added"] as? [[String: Any]]) ?? []
            let labels = added.compactMap { ($0["account"] as? [String: Any])?["label"] as? String }.filter { !$0.isEmpty }
            if labels.isEmpty {
                log("🔑 \(ext.displayName): phiên \(provider) đã đổi.")
            } else {
                log("🔑 \(ext.displayName): tài khoản \(labels.joined(separator: ", ")) (\(provider)).")
            }
            // Host already debounces vscode.lm refresh; do not send another lmRefresh wave from Swift.
        case "authAccounts":
            applyAuthAccounts(event, ext: ext)
        case "authNeedProvider":
            log("🔑 \(ext.displayName) cần đăng nhập “\(event["provider"] as? String ?? "")” — mở view/cài đặt của extension để đăng nhập, rồi Reload Window.")
        case "lmModels":
            if let vendor = event["vendor"] as? String {
                updateModels(ext: ext, vendor: vendor, raw: (event["models"] as? [[String: Any]]) ?? [], error: event["error"] as? String)
            }
        case "lmChunk":
            if let id = event["id"] as? String, let text = event["text"] as? String { lmStreams[id]?.continuation.yield(text) }
        case "lmDone":
            if let id = event["id"] as? String, let entry = lmStreams.removeValue(forKey: id) { entry.continuation.finish() }
        case "lmError":
            if let id = event["id"] as? String, let entry = lmStreams.removeValue(forKey: id) {
                entry.continuation.finish(throwing: ExtensionModelError.failed(event["message"] as? String ?? "Extension error"))
            }
        case "fileChanged":
            session.filesChanged = true
            scheduleFilesChanged()
        case "done":
            session.sawDone = true
            clearBusy(session)
        case "idle":
            // The host stays alive for its tabs / model provider; the command itself has finished.
            clearBusy(session)
        case "treeRegistered":
            if let view = event["view"] as? String { session.treeViews.insert(view) }
        case "treeChanged":
            if let view = event["view"] as? String { treeVersions[Self.treeKey(ext.id, view), default: 0] += 1 }
        case "treeMeta":
            if let view = event["view"] as? String { treeMeta[Self.treeKey(ext.id, view)] = ExtensionTreeMeta(event) }
        case "treeChildren":
            treeChildrenArrived(event, ext: ext)
        case "statusItem":
            statusItemChanged(event, session: session, ext: ext)
        case "context":
            if let key = event["key"] as? String {
                let value = event["value"]
                var keys = contextKeys[ext.id] ?? [:]
                if value == nil || value is NSNull || (value as? Bool) == false { keys[key] = nil }
                else { keys[key] = (value as? String) ?? (value as? NSNumber)?.stringValue ?? "true" }
                contextKeys[ext.id] = keys
            }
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
            clearBusy(session)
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
        authAccounts.removeAll { $0.extensionID == ext.id }
        clearBusy(session)
        hostStatus = ""
        for (id, entry) in lmStreams where entry.sessionID == session.id {
            lmStreams[id] = nil
            entry.continuation.finish(throwing: ExtensionModelError.failed("Extension host đã dừng."))
        }
        for target in webviewPanels where target.sessionID == session.id { target.hostEnded = true }
        hostEndedForTrees(session: session, ext: ext)
        try? FileManager.default.removeItem(at: session.inbox)
        let code = (status & 0x7f) != 0 ? 128 + (status & 0x7f) : (status >> 8)
        if !session.sawDone && !session.stopRequested && code != 0, let relaunch = session.relaunch,
           autoRepair(ext: ext, code: Int(code), output: session.rawTail, relaunch: relaunch) {
            if session.filesChanged { onFilesChanged?() }
            return
        }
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
        AppDiagnosticLog.shared.record("extensions", "host stop requested")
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

    /// Why VS Code would activate `ext` now, from its own `activationEvents` (nil = not at startup). Only what the
    /// extension declares counts: `*`, `onStartupFinished`, `onLanguage:<id>` of the open file,
    /// `workspaceContains:<pattern>` and, for extensions offering chat models, `onLanguageModelChat…`.
    public func startupActivationReason(_ ext: InstalledExtension, activeFile: URL?, workspaceRoot: URL) -> String? {
        let events = ext.activationEvents ?? []
        if let hit = events.first(where: { $0 == "*" || $0 == "onStartupFinished" }) { return hit }
        if let file = activeFile, let language = Self.languageID(for: file),
           events.contains("onLanguage:" + language) { return "onLanguage:" + language }
        for event in events where event.hasPrefix("workspaceContains:") {
            let pattern = String(event.dropFirst("workspaceContains:".count))
            if Self.workspaceContains(pattern, root: workspaceRoot) { return event }
        }
        if !(ext.modelVendors ?? []).isEmpty, let hit = events.first(where: { $0.hasPrefix("onLanguageModelChat") }) { return hit }
        return nil
    }

    static func languageID(for file: URL) -> String? {
        let map: [String: String] = [
            "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascriptreact",
            "ts": "typescript", "tsx": "typescriptreact", "py": "python", "rb": "ruby", "go": "go", "rs": "rust",
            "java": "java", "kt": "kotlin", "swift": "swift", "c": "c", "h": "c", "cpp": "cpp", "cc": "cpp", "hpp": "cpp",
            "cs": "csharp", "php": "php", "html": "html", "htm": "html", "css": "css", "scss": "scss", "less": "less",
            "json": "json", "jsonc": "jsonc", "md": "markdown", "yml": "yaml", "yaml": "yaml", "toml": "toml",
            "sh": "shellscript", "bash": "shellscript", "zsh": "shellscript", "lua": "lua", "dart": "dart",
            "vue": "vue", "svelte": "svelte", "xml": "xml", "sql": "sql", "m": "objective-c", "mm": "objective-cpp"
        ]
        return map[file.pathExtension.lowercased()]
    }

    /// `**/package.json`, `*.csproj`, `.git` … checked against the project root (one level deep, like a quick scan).
    static func workspaceContains(_ pattern: String, root: URL) -> Bool {
        let last = pattern.split(separator: "/").last.map(String.init) ?? pattern
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return false }
        func matches(_ name: String) -> Bool {
            if !last.contains("*") { return name == last }
            let parts = last.components(separatedBy: "*")
            return name.hasPrefix(parts.first ?? "") && name.hasSuffix(parts.last ?? "")
        }
        if names.contains(where: matches) { return true }
        guard pattern.hasPrefix("**/") else { return false }
        for dir in names where !dir.hasPrefix(".") && dir != "node_modules" {
            if let inner = try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path), inner.contains(where: matches) {
                return true
            }
        }
        return false
    }

    /// Activates, once per launch, the extensions whose own `activationEvents` ask for it (see
    /// `startupActivationReason`). Commands and views still activate their extension on first use.
    public func autostartMarkedExtensions(activeFile: URL?, workspaceRoot: URL) async {
        guard !didAutostart else { return }
        didAutostart = true
        let due = installed.filter { ext in
            ext.enabled && ext.hasMain && startupActivationReason(ext, activeFile: activeFile, workspaceRoot: workspaceRoot) != nil
        }
        for ext in due {
            log("· \(ext.displayName): kích hoạt theo activationEvents (\(startupActivationReason(ext, activeFile: activeFile, workspaceRoot: workspaceRoot) ?? ""))")
            var waited = 0
            while runningCommandID != nil, waited < 40 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
            }
            await activate(ext, activeFile: activeFile, workspaceRoot: workspaceRoot, linger: 10, interactive: false)
        }
    }

    /// Lines not published yet. Extension hosts print in bursts, and the app shell observes this service, so every
    /// appended line re-ran the shell's body; lines are now published together at most four times a second.
    private var pendingLog: [String] = []
    private var logFlush: Task<Void, Never>?

    private func log(_ text: String) {
        if (pendingLog.last ?? hostLog.last) == text { return }
        pendingLog.append(text)
        guard logFlush == nil else { return }
        logFlush = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.flushLog()
        }
    }

    private func flushLog() {
        logFlush = nil
        guard !pendingLog.isEmpty else { return }
        var lines = hostLog
        lines.append(contentsOf: pendingLog)
        pendingLog.removeAll()
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        hostLog = lines
    }

    public func clearLog() {
        pendingLog.removeAll()
        hostLog.removeAll()
    }

    // MARK: - Busy state

    /// The "Running…" state belongs to the session that started it; a long-lived host of another extension (tabs,
    /// model provider) no longer keeps every button disabled.
    private func clearBusy(_ session: ExtensionHostSession) {
        session.busy = false
        recomputeBusy()
    }

    private func recomputeBusy() {
        let stillBusy = sessions.values.contains { $0.busy && !$0.ended }
        if !stillBusy { runningCommandID = nil }
    }

    private func waitForExit(_ session: ExtensionHostSession, seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !session.ended, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    // MARK: - Reload (VS Code "Reload Window" / applying a new .vsix without restarting the app)

    /// Restarts the hosts of the given extensions (all running ones when nil), keeping their mode.
    public func reloadExtensions(_ ids: [String]?) async {
        let targets = (ids ?? Array(sessions.keys)).compactMap { id -> (String, ExtensionHostSession)? in
            guard let session = sessions[id], !session.ended else { return nil }
            return (id, session)
        }
        if targets.isEmpty {
            let enabled = installed.filter { $0.enabled && $0.hasMain }
            guard !enabled.isEmpty else {
                message = "Không có extension nào đang chạy để tải lại."
                return
            }
            ensureHostScript()
            ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
            for ext in enabled {
                await startHost(ext: ext, command: nil, viewID: nil, activeFile: lastActiveFile,
                                workspaceRoot: lastWorkspaceRoot ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                                linger: 6, serve: true)
            }
            message = "Đã chạy lại \(enabled.count) extension."
            return
        }
        var plans: [(String, Bool, URL?, URL?)] = []
        for (id, session) in targets {
            plans.append((id, session.serve || !session.vendors.isEmpty, session.activeFile, session.workspaceRoot))
            stopHost(extensionID: id)
        }
        for (_, session) in targets { await waitForExit(session, seconds: 12) }
        ensureHostScript()
        for (id, serve, file, root) in plans {
            guard let ext = installed.first(where: { $0.id == id }), ext.enabled, ext.hasMain else { continue }
            await startHost(ext: ext, command: nil, viewID: nil, activeFile: file,
                            workspaceRoot: root ?? lastWorkspaceRoot ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                            linger: 6, serve: serve)
        }
        message = "Đã tải lại \(plans.count) extension."
        refreshAllExtensionModels()
    }

    /// Ask every live host to re-read accounts and language-model lists (no app relaunch).
    func refreshAllExtensionModels(session: ExtensionHostSession? = nil) {
        modelRefreshTask?.cancel()
        modelRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            let targets: [ExtensionHostSession]
            if let session, !session.ended {
                targets = [session]
            } else {
                targets = self.sessions.values.filter { !$0.ended }
            }
            for host in targets {
                self.pushKnownAccounts(to: host)
                host.send(["type": "authRefresh"])
            }
            // A provider that only registers after the patch (or after the account switch) needs a second
            // push: without it the model list stays empty and the picker says the model does not exist.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            for host in self.sessions.values where !host.ended {
                for vendor in host.vendors {
                    host.send(["type": "lmRefresh", "vendor": vendor, "silent": false])
                }
            }
        }
    }

    /// Opens the extension's account picker (`forceNewSession`) for this authentication provider.
    public func switchExtensionAccount(extensionID: String, provider: String) {
        guard let session = sessions[extensionID], !session.ended else {
            message = "Extension chưa chạy — bật host rồi đổi tài khoản."
            return
        }
        log("🔑 Đổi tài khoản \(provider)…")
        // Read the account the user is signed in to before asking for the switch, so the host can pick it.
        Task { @MainActor [weak self] in
            await self?.refreshGuestCursorAccount()
            guard let self, let session = self.sessions[extensionID], !session.ended else { return }
            self.pushKnownAccounts(to: session)
            session.send(["type": "authSwitch", "provider": provider])
        }
    }

    /// Tells the host which account the user is already signed in to (the Cursor account of the terminal VM).
    /// The extension asks to "switch to the account I am logged in with"; with this the host can complete the
    /// switch on its own instead of opening a picker that the user has to answer.
    private func pushKnownAccounts(to session: ExtensionHostSession) {
        guard !session.ended else { return }
        let email = signedInCursorAccount()
        guard !email.isEmpty else { return }
        let account = ["id": email, "label": email]
        // Named providers first. The wildcard covers the provider the app does not know the id of yet —
        // the host applies it to the provider the extension registers.
        let providers = Set(authAccounts.filter { $0.extensionID == session.extensionID }.map { $0.provider })
        for provider in providers {
            session.send(["type": "knownAccounts", "provider": provider, "accounts": [account]])
        }
        if providers.isEmpty {
            session.send(["type": "knownAccounts", "provider": "", "accounts": [account]])
        }
    }

    /// The Cursor account the user is signed in to. The extension signs in through the Cursor user-data in
    /// the guest, so that account comes first; the Cursor CLI has its own login and is the fallback.
    private func signedInCursorAccount() -> String {
        let guest = cachedGuestCursorAccount
        if !guest.isEmpty { return guest }
        return CursorCLIService.shared.accountEmail
    }

    /// The account read from the guest's Cursor user-data (cached: reading it needs the VM).
    private var cachedGuestCursorAccount: String {
        get { UserDefaults.standard.string(forKey: "3012.cursor.guestAccount") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "3012.cursor.guestAccount") }
    }

    /// Reads the signed-in Cursor account from the guest so an account switch can pick it without the user
    /// answering a picker.
    func refreshGuestCursorAccount() async {
        let email = await ExtensionEnvironmentUpdater.cursorSignedInAccount()
        guard !email.isEmpty, email != cachedGuestCursorAccount else { return }
        cachedGuestCursorAccount = email
        log("🔑 Tài khoản Cursor đang đăng nhập: \(email)")
    }

    private func applyAuthAccounts(_ event: [String: Any], ext: InstalledExtension) {
        let provider = event["provider"] as? String ?? ""
        guard !provider.isEmpty else { return }
        let preferred = event["preferred"] as? String ?? ""
        let raw = (event["accounts"] as? [[String: Any]]) ?? []
        let next: [ExtensionAuthAccount] = raw.compactMap { item in
            let accountID = item["id"] as? String ?? ""
            guard !accountID.isEmpty else { return nil }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? accountID
            return ExtensionAuthAccount(
                extensionID: ext.id,
                extensionName: ext.displayName,
                provider: provider,
                accountID: accountID,
                label: label,
                preferred: accountID == preferred || (preferred.isEmpty && raw.count == 1)
            )
        }
        authAccounts.removeAll { $0.extensionID == ext.id && $0.provider == provider }
        authAccounts.append(contentsOf: next)
        // The host now knows which accounts exist: hand it the account the user is signed in to, so a later
        // switch can pick it without a picker.
        if let session = sessions[ext.id], !session.ended {
            pushKnownAccounts(to: session)
        }
    }

    /// After a patch-mode write: keep the workbench hook and restart hosts. Do not kill the iOS process —
    /// a full relaunch drops the VM and every live host, which is slower than VS Code's Reload Window.
    func applyWorkbenchPatchAndRelaunch() async {
        ExtensionEnvironmentUpdater.ensureWorkbenchLayout()
        await reloadExtensions(nil)
        refreshAllExtensionModels()
    }

    func relaunchAppForExtensionPatch() async {
        guard !workbenchRelaunchQueued else { return }
        workbenchRelaunchQueued = true
        message = "Đang mở lại Cityiscoding để áp dụng patch workbench…"
        log("↻ Mở lại app để áp dụng thay đổi extension (patch mode).")
        _ = await AlpinePersistenceService.shared.saveNow(reason: "extension-workbench-patch")
        AlpineTerminalManager.shared.persistSessions()
        // No VM start waits in the relaunched app: the script attaches and detaches.
        JITStatusService.shared.relaunchWithJIT(forVMStart: false)
    }

    // MARK: - Native prompts (showInputBox / showQuickPick / message buttons)

    private func handlePrompt(_ event: [String: Any], session: ExtensionHostSession, ext: InstalledExtension) {
        guard let id = event["id"] as? String else { return }
        let previous = promptChain
        let name = ext.displayName
        promptChain = Task { @MainActor [weak session] in
            await previous?.value
            guard let session, !session.ended else { return }
            let value = await ExtensionPromptPresenter.present(event, extensionName: name)
            session.send(["type": "uiResponse", "id": id, "value": value ?? NSNull()])
        }
    }

    /// `env.openExternal`: like VS Code, ask before leaving the app (sign-in / API key pages).
    private func confirmOpenExternal(_ link: String, ext: InstalledExtension) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return }
        let previous = promptChain
        let name = ext.displayName
        promptChain = Task { @MainActor in
            await previous?.value
            let request: [String: Any] = [
                "kind": "message", "modal": true,
                "message": "\(name) muốn mở trang web / wants to open:",
                "detail": link,
                "items": ["Mở / Open"]
            ]
            let answer = await ExtensionPromptPresenter.present(request, extensionName: name)
            if (answer as? Int) == 0 { UIApplication.shared.open(url, options: [:], completionHandler: nil) }
        }
    }

    // MARK: - Language models from extensions (vscode.lm) → agent

    private static func providerKey(_ extensionID: String, _ vendor: String) -> String { extensionID + "/" + vendor }

    /// `vscode-ext://<extension id>/<vendor>` is the base URL of the agent profile for an extension's models.
    public static func modelBaseURL(extensionID: String, vendor: String) -> String {
        "vscode-ext://\(extensionID)/\(vendor)"
    }

    static func parseModelBaseURL(_ raw: String) -> (extensionID: String, vendor: String)? {
        guard raw.hasPrefix("vscode-ext://") else { return nil }
        let rest = raw.dropFirst("vscode-ext://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let ext = String(rest[..<slash])
        let vendor = String(rest[rest.index(after: slash)...]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !ext.isEmpty, !vendor.isEmpty else { return nil }
        return (ext, vendor)
    }

    private func noteVendors(_ vendors: [String], ext: InstalledExtension) {
        guard let index = installed.firstIndex(where: { $0.id == ext.id }) else { return }
        var record = installed[index]
        var known = record.modelVendors ?? []
        var changed = false
        for vendor in vendors where !known.contains(vendor) {
            known.append(vendor)
            changed = true
        }
        guard changed else { return }
        record.modelVendors = known
        installed[index] = record
        persist()
        log("🧠 \(ext.displayName) cung cấp model: \(known.joined(separator: ", "))")
    }

    private func updateModels(ext: InstalledExtension, vendor: String, raw: [[String: Any]], error: String?) {
        let models: [AIModelInfo] = raw.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            let context = (item["maxInputTokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            return AIModelInfo(id: id, displayName: item["name"] as? String, contextWindow: context)
        }
        let key = Self.providerKey(ext.id, vendor)
        let sig = (error ?? "") + "|" + models.map { "\($0.id)\($0.displayName ?? "")" }.joined(separator: ",")
        if lastModelSig[key] == sig { return }
        lastModelSig[key] = sig
        let entry = ExtensionModelProvider(extensionID: ext.id, extensionName: ext.displayName, vendor: vendor, models: models, error: error)
        if let index = modelProviders.firstIndex(where: { $0.id == key }) {
            modelProviders[index] = entry
        } else {
            modelProviders.append(entry)
        }
        modelsVersion[key, default: 0] += 1
        if let error {
            log("✖︎ \(ext.displayName): không lấy được model (\(error))")
        } else if models.isEmpty {
            log("· \(ext.displayName): chưa có model nào — có thể cần nhập API key (nút “Quản lý model / API key”).")
        } else {
            log("🧠 \(ext.displayName): \(models.count) model đã có trong Agent.")
        }
        AIAgentService.current?.upsertExtensionModels(extensionID: ext.id, extensionName: ext.displayName, vendor: vendor, models: models)
    }

    /// Makes sure the extension's host runs and has registered `vendor`.
    private func ensureServing(extensionID: String, vendor: String) async throws -> ExtensionHostSession {
        if sessions[extensionID] == nil || sessions[extensionID]?.ended == true {
            guard let ext = installed.first(where: { $0.id == extensionID }) else {
                throw ExtensionModelError.failed("Extension \(extensionID) không còn được cài.")
            }
            guard ext.enabled, ext.hasMain else { throw ExtensionModelError.failed("Extension \(ext.displayName) đang tắt.") }
            await startHost(ext: ext, command: nil, viewID: nil, activeFile: nil,
                            workspaceRoot: lastWorkspaceRoot ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                            linger: 0, interactive: true, serve: true)
        }
        guard let session = sessions[extensionID], !session.ended else {
            throw ExtensionModelError.failed(message.isEmpty ? "Không khởi động được extension host." : message)
        }
        session.serve = true
        // Node on the emulator is slow to start; extensions register their provider during activate().
        let deadline = Date().addingTimeInterval(120)
        while !session.vendors.contains(vendor), !session.ended, Date() < deadline {
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard session.vendors.contains(vendor), !session.ended else {
            throw ExtensionModelError.failed("Extension chưa đăng ký nhà cung cấp model “\(vendor)”.")
        }
        return session
    }

    /// Lists the models of an extension provider; may show the extension's own API-key prompt (non-silent).
    public func extensionModels(baseURL: String) async throws -> [AIModelInfo] {
        guard let target = Self.parseModelBaseURL(baseURL) else { throw ExtensionModelError.failed("Base URL không hợp lệ: \(baseURL)") }
        let session = try await ensureServing(extensionID: target.extensionID, vendor: target.vendor)
        let key = Self.providerKey(target.extensionID, target.vendor)
        let before = modelsVersion[key, default: 0]
        session.send(["type": "lmRefresh", "vendor": target.vendor, "silent": false])
        let deadline = Date().addingTimeInterval(180)
        while modelsVersion[key, default: 0] == before, !session.ended, Date() < deadline {
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard let entry = modelProviders.first(where: { $0.id == key }) else {
            throw ExtensionModelError.failed("Extension không trả về danh sách model.")
        }
        if let error = entry.error { throw ExtensionModelError.failed(error) }
        return entry.models
    }

    /// Streams a chat answer from an extension's language model provider.
    public func modelStream(baseURL: String, model: String, system: String, history: [AIChatTurn],
                            temperature: Double?, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                do {
                    guard let target = Self.parseModelBaseURL(baseURL) else {
                        throw ExtensionModelError.failed("Base URL không hợp lệ: \(baseURL)")
                    }
                    let session = try await self.ensureServing(extensionID: target.extensionID, vendor: target.vendor)
                    var messages: [[String: Any]] = history.map { ["role": $0.role.rawValue, "text": $0.text] }
                    // vscode.lm has no system role: the instructions travel in front of the first user message.
                    let trimmedSystem = system.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedSystem.isEmpty {
                        if let first = messages.firstIndex(where: { ($0["role"] as? String) == "user" }) {
                            messages[first]["text"] = trimmedSystem + "\n\n---\n\n" + ((messages[first]["text"] as? String) ?? "")
                        } else {
                            messages.insert(["role": "user", "text": trimmedSystem], at: 0)
                        }
                    }
                    let requestID = "c" + String(UUID().uuidString.prefix(8)).lowercased()
                    self.lmStreams[requestID] = (session.id, continuation)
                    var payload: [String: Any] = ["type": "lmChat", "id": requestID, "vendor": target.vendor, "model": model,
                                                  "messages": messages, "maxTokens": maxTokens]
                    if let temperature { payload["temperature"] = temperature }
                    session.send(payload)
                    continuation.onTermination = { [weak self, weak session] _ in
                        Task { @MainActor in
                            guard let self, self.lmStreams.removeValue(forKey: requestID) != nil else { return }
                            session?.send(["type": "lmCancel", "id": requestID])
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Runs the provider's management command (usually "enter API key") in its host.
    public func manageModels(extensionID: String, vendor: String) async {
        guard let ext = installed.first(where: { $0.id == extensionID }) else { return }
        if let command = ext.modelManagementCommands?[vendor] {
            if let session = sessions[extensionID], !session.ended {
                session.send(["type": "command", "id": command])
            } else {
                await startHost(ext: ext, command: ExtensionCommand(id: command, title: command), viewID: nil, activeFile: nil,
                                workspaceRoot: lastWorkspaceRoot ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                                linger: 0, serve: true)
            }
        } else {
            _ = try? await extensionModels(baseURL: Self.modelBaseURL(extensionID: extensionID, vendor: vendor))
        }
    }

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

/// Models one extension offers through `vscode.lm.registerLanguageModelChatProvider`.
public struct ExtensionModelProvider: Identifiable, Equatable {
    public var id: String { extensionID + "/" + vendor }
    public let extensionID: String
    public let extensionName: String
    public let vendor: String
    public let models: [AIModelInfo]
    public let error: String?
}

/// One `vscode.authentication` account (email / label) reported by a running extension host.
public struct ExtensionAuthAccount: Identifiable, Equatable {
    public var id: String { extensionID + "/" + provider + "/" + accountID }
    public let extensionID: String
    public let extensionName: String
    public let provider: String
    public let accountID: String
    public let label: String
    public let preferred: Bool
}

public enum ExtensionModelError: LocalizedError {
    case failed(String)
    public var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}

extension ExtensionManagerService {
    /// Entry points for `AIProviderClient` (format `.vscodeExtension`).
    static func listModelsForAgent(baseURL: String) async throws -> [AIModelInfo] {
        guard let manager = current else { throw ExtensionModelError.failed("Extension manager chưa sẵn sàng.") }
        return try await manager.extensionModels(baseURL: baseURL)
    }

    static func streamForAgent(baseURL: String, model: String, system: String, history: [AIChatTurn],
                               temperature: Double?, maxTokens: Int) -> AsyncThrowingStream<String, Error> {
        guard let manager = current else {
            return AsyncThrowingStream { $0.finish(throwing: ExtensionModelError.failed("Extension manager chưa sẵn sàng.")) }
        }
        return manager.modelStream(baseURL: baseURL, model: model, system: system, history: history,
                                   temperature: temperature, maxTokens: maxTokens)
    }
}


// MARK: - Tree views, status bar items, contributed menus (VS Code UI an extension asks for)

public struct ExtensionTreeNode: Identifiable, Equatable {
    public var id: String { handle }
    public let handle: String
    public let label: String
    public let description: String
    public let tooltip: String
    /// 0 none, 1 collapsed, 2 expanded (vscode.TreeItemCollapsibleState).
    public let state: Int
    public let icon: String
    public let contextValue: String
    public let hasCommand: Bool
    /// -1 none, 0 unchecked, 1 checked.
    public let checkbox: Int

    init(_ raw: [String: Any]) {
        handle = raw["handle"] as? String ?? UUID().uuidString
        label = raw["label"] as? String ?? ""
        description = raw["description"] as? String ?? ""
        tooltip = raw["tooltip"] as? String ?? ""
        state = (raw["state"] as? NSNumber)?.intValue ?? 0
        icon = raw["icon"] as? String ?? ""
        contextValue = raw["contextValue"] as? String ?? ""
        hasCommand = raw["hasCommand"] as? Bool ?? false
        checkbox = (raw["checkbox"] as? NSNumber)?.intValue ?? -1
    }
}

public struct ExtensionTreeMeta: Equatable {
    public var title = ""
    public var message = ""
    public var description = ""

    init(_ raw: [String: Any]) {
        title = raw["title"] as? String ?? ""
        message = raw["message"] as? String ?? ""
        description = raw["description"] as? String ?? ""
    }
}

public struct ExtensionTreePage {
    public let nodes: [ExtensionTreeNode]
    public let meta: ExtensionTreeMeta
}

public struct ExtensionStatusItem: Identifiable, Equatable {
    public var id: String { sessionID + "/" + sid }
    public let sessionID: String
    public let sid: String
    public let extensionID: String
    public let extensionName: String
    public var name: String
    public var text: String
    public var tooltip: String
    public var hasCommand: Bool

    /// Text without `$(icon)` codicon markers.
    public var plainText: String {
        text.replacingOccurrences(of: "\\$\\([^)]*\\)", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// A command contributed to `menus["view/title"]` or `menus["view/item/context"]`.
public struct ExtensionMenuCommand: Identifiable, Equatable {
    public var id: String { command + "|" + when + "|" + group }
    public let command: String
    public let title: String
    public let when: String
    public let group: String
    public let icon: String
}

/// Static UI a manifest declares for its views.
public struct ExtensionViewContributions {
    public var treeViews: [ExtensionWebviewView] = []
    public var titleMenus: [ExtensionMenuCommand] = []
    public var itemMenus: [ExtensionMenuCommand] = []
    public var welcome: [String: String] = [:]
}

/// Minimal VS Code `when` clause evaluation: `||`, `&&`, `!`, `==`, `!=`, `=~ /re/`, `in`-free. Keys Cityiscoding cannot know
/// count as true so a menu is shown rather than hidden.
enum ExtensionWhen {
    static func matches(_ expression: String, context: [String: String]) -> Bool {
        let expr = expression.trimmingCharacters(in: .whitespaces)
        if expr.isEmpty { return true }
        return expr.components(separatedBy: "||").contains { alternative in
            alternative.components(separatedBy: "&&").allSatisfy { clause($0, context: context) }
        }
    }

    private static func unquote(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let first = value.first, first == "'" || first == "\"", value.last == first {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    private static func clause(_ raw: String, context: [String: String]) -> Bool {
        let text = raw.trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
        if text.isEmpty { return true }
        if let range = text.range(of: "=~") {
            let key = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            var pattern = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
            var options: NSRegularExpression.Options = []
            if pattern.hasPrefix("/"), let end = pattern.lastIndex(of: "/"), end > pattern.startIndex {
                if pattern[pattern.index(after: end)...].contains("i") { options.insert(.caseInsensitive) }
                pattern = String(pattern[pattern.index(after: pattern.startIndex)..<end])
            }
            guard let value = context[key] else { return true }
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return true }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        for op in ["!=", "=="] {
            if let range = text.range(of: op) {
                let key = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let expected = unquote(String(text[range.upperBound...]))
                guard let value = context[key] else { return true }
                return op == "==" ? value == expected : value != expected
            }
        }
        if text.hasPrefix("!") {
            let key = text.dropFirst().trimmingCharacters(in: .whitespaces)
            guard let value = context[key] else { return true }
            return value.isEmpty || value == "false"
        }
        guard let value = context[text] else { return true }
        return !(value.isEmpty || value == "false")
    }
}

extension ExtensionManagerService {
    static func treeKey(_ extensionID: String, _ view: String) -> String { extensionID + "/" + view }

    /// Tree views, menus and welcome texts the extension's package.json declares (read from disk, so extensions
    /// installed by older builds work too).
    public func viewContributions(of ext: InstalledExtension) -> ExtensionViewContributions {
        let root = ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true)
        guard let raw = try? Data(contentsOf: root.appendingPathComponent("package.json")),
              let cleaned = ExtensionStoreService.stripJSONComments(from: raw),
              let pkg = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any] else { return ExtensionViewContributions() }
        let nls = Self.loadNLS(at: root)
        let contributes = (pkg["contributes"] as? [String: Any]) ?? [:]
        var result = ExtensionViewContributions()
        var titles: [String: (title: String, icon: String)] = [:]
        for entry in (contributes["commands"] as? [[String: Any]]) ?? [] {
            guard let command = entry["command"] as? String else { continue }
            var icon = ""
            if let raw = entry["icon"] as? String, raw.hasPrefix("$(") { icon = String(raw.dropFirst(2).dropLast()) }
            titles[command] = (Self.localize(entry["title"] as? String, nls: nls) ?? command, icon)
        }
        if let containers = contributes["views"] as? [String: Any] {
            for key in containers.keys.sorted() {
                for entry in (containers[key] as? [[String: Any]]) ?? [] {
                    guard let viewID = entry["id"] as? String, (entry["type"] as? String) != "webview" else { continue }
                    let name = Self.localize(entry["name"] as? String, nls: nls) ?? viewID
                    result.treeViews.append(ExtensionWebviewView(id: viewID, name: name))
                }
            }
        }
        let menus = (contributes["menus"] as? [String: Any]) ?? [:]
        func menu(_ key: String) -> [ExtensionMenuCommand] {
            ((menus[key] as? [[String: Any]]) ?? []).compactMap { entry in
                guard let command = entry["command"] as? String else { return nil }
                let info = titles[command]
                return ExtensionMenuCommand(command: command, title: info?.title ?? command,
                                            when: entry["when"] as? String ?? "", group: entry["group"] as? String ?? "",
                                            icon: info?.icon ?? "")
            }
        }
        result.titleMenus = menu("view/title")
        result.itemMenus = menu("view/item/context")
        for entry in (contributes["viewsWelcome"] as? [[String: Any]]) ?? [] {
            if let view = entry["view"] as? String, let contents = Self.localize(entry["contents"] as? String, nls: nls) {
                result.welcome[view] = contents
            }
        }
        return result
    }

    /// Context for `when` clauses of one view (plus the item's contextValue for item menus).
    public func whenContext(extensionID: String, view: String, item: ExtensionTreeNode? = nil) -> [String: String] {
        var context = contextKeys[extensionID] ?? [:]
        context["view"] = view
        context["focusedView"] = view
        if let item { context["viewItem"] = item.contextValue }
        return context
    }

    /// Starts (or reuses) the extension's host and waits until it registered `view`.
    private func ensureTreeHost(_ ext: InstalledExtension, view: String) async throws -> ExtensionHostSession {
        if let session = sessions[ext.id], !session.ended, session.treeViews.contains(view) { return session }
        if sessions[ext.id] == nil || sessions[ext.id]?.ended == true {
            await startHost(ext: ext, command: nil, viewID: nil, activeFile: nil,
                            workspaceRoot: lastWorkspaceRoot ?? AlpineRuntimeService.shared.workspaceHostDirectory,
                            linger: 0, interactive: true, serve: true)
        }
        guard let session = sessions[ext.id], !session.ended else {
            throw ExtensionModelError.failed(message.isEmpty ? "Không khởi động được extension host." : message)
        }
        let deadline = Date().addingTimeInterval(120)
        while !session.treeViews.contains(view), !session.ended, Date() < deadline {
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard session.treeViews.contains(view), !session.ended else {
            throw ExtensionModelError.failed("Extension chưa đăng ký view “\(view)” (có thể nó cần một lệnh hoặc đăng nhập trước).")
        }
        return session
    }

    /// Children of `handle` (nil = root) in an extension tree view.
    public func treeChildren(_ ext: InstalledExtension, view: String, handle: String?) async throws -> ExtensionTreePage {
        let session = try await ensureTreeHost(ext, view: view)
        let requestID = "t" + String(UUID().uuidString.prefix(8)).lowercased()
        session.send(["type": "treeChildren", "view": view, "handle": handle ?? "", "requestId": requestID])
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if let entry = self?.treeRequests.removeValue(forKey: requestID) {
                entry.continuation.resume(throwing: ExtensionModelError.failed("Extension không trả lời trong 60 giây."))
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            treeRequests[requestID] = (session.id, continuation)
        }
    }

    public func setTreeOpen(_ open: Bool, ext: InstalledExtension, view: String) {
        sessions[ext.id]?.send(["type": "treeOpen", "view": view, "open": open])
    }

    public func treeClick(_ node: ExtensionTreeNode, ext: InstalledExtension, view: String) {
        sessions[ext.id]?.send(["type": "treeClick", "view": view, "handle": node.handle])
    }

    public func treeExpanded(_ node: ExtensionTreeNode, expanded: Bool, ext: InstalledExtension, view: String) {
        sessions[ext.id]?.send(["type": "treeExpand", "view": view, "handle": node.handle, "expanded": expanded])
    }

    public func treeCheckbox(_ node: ExtensionTreeNode, checked: Bool, ext: InstalledExtension, view: String) {
        sessions[ext.id]?.send(["type": "treeCheckbox", "view": view, "handle": node.handle, "checked": checked])
    }

    public func treeItemCommand(_ command: String, node: ExtensionTreeNode?, ext: InstalledExtension, view: String) {
        guard let session = sessions[ext.id], !session.ended else { return }
        if let node {
            session.send(["type": "treeItemCommand", "view": view, "handle": node.handle, "id": command])
        } else {
            session.send(["type": "command", "id": command])
        }
    }

    public func statusItemClicked(_ item: ExtensionStatusItem) {
        guard let session = sessions[item.extensionID], session.id == item.sessionID, !session.ended else { return }
        session.send(["type": "statusClick", "sid": item.sid])
    }

    fileprivate func treeChildrenArrived(_ event: [String: Any], ext: InstalledExtension) {
        guard let requestID = event["requestId"] as? String, let entry = treeRequests.removeValue(forKey: requestID) else { return }
        if let error = event["error"] as? String {
            entry.continuation.resume(throwing: ExtensionModelError.failed(error))
            return
        }
        let nodes = ((event["items"] as? [[String: Any]]) ?? []).map(ExtensionTreeNode.init)
        let meta = ExtensionTreeMeta(event)
        if let view = event["view"] as? String { treeMeta[Self.treeKey(ext.id, view)] = meta }
        entry.continuation.resume(returning: ExtensionTreePage(nodes: nodes, meta: meta))
    }

    fileprivate func statusItemChanged(_ event: [String: Any], session: ExtensionHostSession, ext: InstalledExtension) {
        guard let sid = event["sid"] as? String else { return }
        let visible = event["visible"] as? Bool ?? false
        statusItems.removeAll { $0.sessionID == session.id && $0.sid == sid }
        guard visible else { return }
        statusItems.append(ExtensionStatusItem(sessionID: session.id, sid: sid, extensionID: ext.id, extensionName: ext.displayName,
                                               name: event["name"] as? String ?? "", text: event["text"] as? String ?? "",
                                               tooltip: event["tooltip"] as? String ?? "", hasCommand: event["command"] as? Bool ?? false))
    }

    fileprivate func hostEndedForTrees(session: ExtensionHostSession, ext: InstalledExtension) {
        for (id, entry) in treeRequests where entry.sessionID == session.id {
            treeRequests[id] = nil
            entry.continuation.resume(throwing: ExtensionModelError.failed("Extension host đã dừng."))
        }
        statusItems.removeAll { $0.sessionID == session.id }
        for view in session.treeViews { treeVersions[Self.treeKey(ext.id, view), default: 0] += 1 }
    }
}


// MARK: - Self-healing extension hosts

extension ExtensionManagerService {
    /// Terminal VM: the extension folder reaches the guest through the `ext3012` 9p share at /opt/3012-ext. Checks
    /// that the host script and the extension are visible there, mounts the shares again if not, and explains what
    /// is wrong instead of letting node die with MODULE_NOT_FOUND.
    func ensureGuestSees(_ ext: InstalledExtension) async -> Bool {
        let mount = ExtensionPaths.guestMount
        let check = "test -f \(mount)/.host/host.js && test -d \(SSHWorkspaceService.shellQuote(mount + "/" + ext.directoryName)) && echo __3012_OK__"
        if (await VMGuestSSH.shared.run(check, timeout: 20)).output.contains("__3012_OK__") { return true }
        log("· Thư mục extension chưa thấy trong máy ảo: đang gắn lại thư mục chia sẻ…")
        await VMGuestSetup.refreshGuestHooks()
        if (await VMGuestSSH.shared.run(check, timeout: 20)).output.contains("__3012_OK__") {
            log("✓ Đã gắn lại thư mục chia sẻ.")
            return true
        }
        let probe = await VMGuestSSH.shared.run("grep ' 9p ' /proc/mounts; ls /sys/bus/virtio/drivers/9pnet_virtio 2>/dev/null | head -n 5", timeout: 15)
        if probe.output.contains("virtio") || probe.output.contains(" 9p ") {
            message = "Máy ảo có thư mục chia sẻ nhưng chưa thấy extension \(ext.displayName). Hãy cài lại extension."
        } else {
            message = "Máy ảo đang chạy chưa có thư mục chia sẻ (được khởi động trước bản sửa này). Hãy tắt máy ảo rồi mở lại terminal để gắn thư mục, sau đó kích hoạt lại extension."
        }
        log("✖︎ " + message)
        return false
    }

    /// Reads why a host died and fixes what can be fixed (shares, missing npm modules, node killed by the
    /// emulator), then starts it again once. Returns true when a retry was scheduled.
    /// "Cursor workbench file not found" & co: the extension patches the desktop editor's UI files.
    nonisolated static func needsDesktopWorkbench(_ text: String) -> Bool {
        let lower = text.lowercased()
        let workbench = lower.contains("workbench") || lower.contains("resources/app/out") || lower.contains("out/vs/")
        let missing = ["未找到", "找不到", "not found", "cannot find", "could not find", "unable to find", "unable to locate",
                       "no such file", "enoent", "không tìm thấy", "不兼容", "模式", "补丁"].contains { lower.contains($0) }
        return workbench && missing
    }

    func autoRepair(ext: InstalledExtension, code: Int, output: [String], relaunch: @escaping () -> Void) -> Bool {
        let now = Date()
        if let last = autoRepairs[ext.id], now.timeIntervalSince(last) < 120 { return false }
        let text = output.joined(separator: "\n")
        let alpine = AlpineRuntimeService.shared
        var fix: (@MainActor () async -> Bool)?
        var reason = ""
        if text.contains("Cannot find module '\(ExtensionPaths.guestMount)") {
            reason = "thiếu file host/extension trong máy ảo"
            fix = { [weak self] in
                guard let self else { return false }
                self.ensureHostScript()
                return alpine.usesVM ? await self.ensureGuestSees(ext) : true
            }
        } else if let module = Self.missingModule(in: text) {
            reason = "thiếu module npm '\(module)'"
            let dir = alpine.guestPath(for: ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true))
            fix = { [weak self] in
                self?.log("· Đang cài phụ thuộc npm cho \(ext.displayName)…")
                let script = "cd \(SSHWorkspaceService.shellQuote(dir)) && (npm install --omit=dev --no-audit --no-fund --ignore-scripts >/dev/null 2>&1 || npm install --no-audit --no-fund \(SSHWorkspaceService.shellQuote(module)) >/dev/null 2>&1) && echo __3012_OK__"
                if alpine.usesVM {
                    return (await VMGuestSSH.shared.run(script, timeout: 600)).output.contains("__3012_OK__")
                }
                return false
            }
        } else if case let needs = ExtensionSystemNeeds.parse(text).filter({ !(systemNeedsTried[ext.id] ?? []).contains($0) }),
                  !needs.isEmpty, !systemNeedsInFlight.contains(ext.id) {
            reason = "hệ thống thiếu " + needs.map(\.label).joined(separator: ", ")
            systemNeedsTried[ext.id, default: []].formUnion(needs)
            fix = { [weak self] in
                guard let self else { return false }
                return await self.installSystemNeeds(needs, ext: ext)
            }
        } else if code == 132 || code == 139 {
            reason = "node bị dừng đột ngột (exit \(code))"
            fix = {
                AlpineNodeCompat.shared.invalidate()
                return await AlpineNodeCompat.shared.ensureNode(userInitiated: true, allowInstall: true)
            }
        }
        if fix == nil {
            let appFiles = ExtensionEnvironmentUpdater.missingAppPaths(in: text)
            if !appFiles.isEmpty {
                reason = "thiếu file Cursor appRoot " + appFiles.joined(separator: ", ")
                fix = {
                    ExtensionEnvironmentUpdater.noteMissingAppFiles(appFiles)
                    return true
                }
            } else if Self.needsDesktopWorkbench(text) || text.contains("urlService.registerHandler") || text.contains("workbench 补丁") {
                reason = "workbench patch surface"
                fix = {
                    await ExtensionEnvironmentUpdater.installPatchSurfaceInGuest()
                    return true
                }
            }
        }
        guard let fix else { return false }
        autoRepairs[ext.id] = now
        log("⚙︎ Tự sửa: \(reason). Sau đó chạy lại \(ext.displayName).")
        Task { @MainActor in
            if await fix() {
                self.log("↻ Chạy lại \(ext.displayName)…")
                relaunch()
            } else {
                self.log("✖︎ Chưa tự sửa được (\(reason)). Xem log phía trên.")
            }
        }
        return true
    }

    /// An extension said it needs a program / library / glibc / Python module (while it runs: `spawn rg ENOENT`,
    /// "sh: clangd: not found", an error notification…). Collected for a moment, installed with apk (pip for Python
    /// modules), then the extension is restarted so it finds them. Each need is tried once per extension per app run.
    func noteSystemNeeds(in text: String, session: ExtensionHostSession, ext: InstalledExtension) {
        guard !text.isEmpty, AlpineRuntimeService.shared.state == .ready || AlpineRuntimeService.shared.usesVM else { return }
        let appFiles = ExtensionEnvironmentUpdater.missingAppPaths(in: text)
        if !appFiles.isEmpty, ExtensionEnvironmentUpdater.noteMissingAppFiles(appFiles) {
            log("⚙︎ \(ext.displayName) thiếu file Cursor appRoot: \(appFiles.joined(separator: ", ")) — đã tạo trên host.")
            Task { await self.reloadExtensions([ext.id]) }
        } else if Self.needsDesktopWorkbench(text) || text.contains("urlService.registerHandler") || text.contains("workbench 补丁") {
            let now = Date()
            if let last = autoRepairs[ext.id], now.timeIntervalSince(last) < 45 { return }
            autoRepairs[ext.id] = now
            let extID = ext.id
            let name = ext.displayName
            log("⚙︎ \(name): gieo this.urlService.registerHandler(this) rồi tải lại host.")
            Task { @MainActor in
                await ExtensionEnvironmentUpdater.installPatchSurfaceInGuest()
                try? await Task.sleep(nanoseconds: 800_000_000)
                self.log("↻ Đã ghi workbench trên guest — khởi động lại \(name)…")
                await self.reloadExtensions([extID])
            }
        }
        let tried = systemNeedsTried[ext.id] ?? []
        var needs = ExtensionSystemNeeds.parse(text).filter { !tried.contains($0) }
        if !AlpineRuntimeService.shared.usesVM {
            // iSH: node comes from AlpineNodeCompat, never from apk's crashing build.
            needs.removeAll { $0 == .command("node") || $0 == .command("npm") || $0 == .command("npx") }
        }
        guard !needs.isEmpty else { return }
        systemNeedsTried[ext.id, default: []].formUnion(needs)
        let first = (systemNeedsPending[ext.id] ?? []).isEmpty
        systemNeedsPending[ext.id, default: []].append(contentsOf: needs)
        guard first else { return }
        Task { @MainActor [weak self] in
            // Gather the other messages of the same failure first (one install, one restart).
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            let batch = self.systemNeedsPending[ext.id] ?? []
            self.systemNeedsPending[ext.id] = nil
            guard !batch.isEmpty else { return }
            self.log("⚙︎ \(ext.displayName) báo thiếu: \(batch.map(\.label).joined(separator: ", ")) — đang tự cài vào Linux…")
            guard await self.installSystemNeeds(batch, ext: ext) else { return }
            if let running = self.sessions[ext.id], !running.ended {
                self.log("↻ Khởi động lại \(ext.displayName) để dùng phần vừa cài…")
                await self.reloadExtensions([ext.id])
            } else if session.ended, let relaunch = session.relaunch {
                self.log("↻ Chạy lại \(ext.displayName)…")
                relaunch()
            }
        }
    }

    /// Installs `needs` in Alpine. True when at least one of them is now available.
    func installSystemNeeds(_ needs: [ExtensionSystemNeed], ext: InstalledExtension) async -> Bool {
        systemNeedsInFlight.insert(ext.id)
        defer { systemNeedsInFlight.remove(ext.id) }
        hostStatus = "\(ext.displayName): đang cài " + needs.map(\.label).joined(separator: ", ") + "…"
        defer { hostStatus = "" }
        let result = await AlpineRuntimeService.shared.exec(ExtensionSystemNeeds.installScript(for: needs), cwd: "/",
                                                            timeout: 1800, maxBytes: 16 * 1024)
        var installed: [String] = []
        var failed: [String] = []
        for line in result.output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("__3012_NEED_OK__ ") { installed.append(String(line.dropFirst(17))) }
            if line.hasPrefix("__3012_NEED_FAIL__ ") { failed.append(String(line.dropFirst(19))) }
        }
        if !installed.isEmpty { log("✓ Đã có: " + installed.joined(separator: ", ")) }
        if !failed.isEmpty {
            log("✖︎ Không tìm thấy gói Alpine cho: " + failed.joined(separator: ", ") + " (cài tay trong terminal nếu extension vẫn cần).")
        }
        if installed.isEmpty && failed.isEmpty {
            log("✖︎ Không chạy được lệnh cài: " + String(result.output.suffix(200)))
        }
        if !installed.isEmpty { await AlpineRuntimeService.shared.refreshEnvironmentSummary(force: true) }
        return !installed.isEmpty
    }

    /// `Cannot find module 'name'` for a package (not a path) in node's output.
    nonisolated static func missingModule(in text: String) -> String? {
        guard let range = text.range(of: "Cannot find module '") else { return nil }
        let rest = text[range.upperBound...]
        guard let end = rest.firstIndex(of: "'") else { return nil }
        let name = String(rest[..<end])
        if name.isEmpty || name.hasPrefix("/") || name.hasPrefix(".") || name.hasPrefix("node:") || name == "vscode" { return nil }
        // "pkg/sub/path" → "pkg", "@scope/pkg/x" → "@scope/pkg"
        let parts = name.split(separator: "/")
        if name.hasPrefix("@"), parts.count >= 2 { return parts[0] + "/" + parts[1] }
        return parts.first.map(String.init)
    }
}

/// A VS Code activity-bar entry an extension contributes (`contributes.viewsContainers.activitybar`): one button in
/// Cityiscoding's activity bar that opens the container's first view (webview as an editor tab, tree as a sheet).
public struct ExtensionActivityContainer: Identifiable, Equatable {
    public var id: String { extensionID + "/" + containerID }
    public let extensionID: String
    public let containerID: String
    public let title: String
    /// PNG/JPEG icon on disk (SVG icons fall back to `symbol` / the title's first letter).
    public let iconFile: URL?
    public let symbol: String?
    public let webviewViews: [ExtensionWebviewView]
    public let treeViews: [ExtensionWebviewView]

    public var monogram: String { String(title.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() }
}

extension ExtensionManagerService {
    /// Codicon names that have a close SF Symbol.
    private static let codiconSymbols: [String: String] = [
        "sparkle": "sparkles", "copilot": "sparkles", "hubot": "sparkles", "comment-discussion": "bubble.left.and.bubble.right",
        "comment": "bubble.left", "robot": "cpu", "beaker": "testtube.2", "database": "cylinder.split.1x2", "server": "server.rack",
        "cloud": "cloud", "book": "book", "rocket": "paperplane", "tools": "wrench.and.screwdriver", "list-tree": "list.bullet.indent",
        "checklist": "checklist", "debug": "ant", "git-branch": "arrow.triangle.branch", "graph": "chart.xyaxis.line", "globe": "globe",
        "terminal": "terminal", "package": "shippingbox", "search": "magnifyingglass", "bug": "ant", "extensions": "square.grid.2x2",
    ]

    /// Activity-bar containers of all enabled extensions (read from their package.json on disk).
    public func loadActivityContainers() -> [ExtensionActivityContainer] {
        var result: [ExtensionActivityContainer] = []
        for ext in installed where ext.enabled {
            let root = ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true)
            guard let raw = try? Data(contentsOf: root.appendingPathComponent("package.json")),
                  let cleaned = ExtensionStoreService.stripJSONComments(from: raw),
                  let pkg = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any],
                  let contributes = pkg["contributes"] as? [String: Any],
                  let containers = (contributes["viewsContainers"] as? [String: Any])?["activitybar"] as? [[String: Any]],
                  !containers.isEmpty else { continue }
            let nls = Self.loadNLS(at: root)
            let views = (contributes["views"] as? [String: Any]) ?? [:]
            for container in containers {
                guard let containerID = container["id"] as? String else { continue }
                var webviews: [ExtensionWebviewView] = []
                var trees: [ExtensionWebviewView] = []
                for entry in (views[containerID] as? [[String: Any]]) ?? [] {
                    guard let viewID = entry["id"] as? String else { continue }
                    let name = Self.localize(entry["name"] as? String, nls: nls) ?? viewID
                    if (entry["type"] as? String) == "webview" {
                        webviews.append(ExtensionWebviewView(id: viewID, name: name))
                    } else {
                        trees.append(ExtensionWebviewView(id: viewID, name: name))
                    }
                }
                guard !webviews.isEmpty || !trees.isEmpty else { continue }
                let title = Self.localize(container["title"] as? String, nls: nls) ?? ext.displayName
                var iconFile: URL?
                var symbol: String?
                if let icon = container["icon"] as? String {
                    if icon.hasPrefix("$(") {
                        symbol = Self.codiconSymbols[String(icon.dropFirst(2).dropLast()).components(separatedBy: "~").first ?? ""]
                    } else {
                        let file = root.appendingPathComponent(icon)
                        let ext = file.pathExtension.lowercased()
                        if ["png", "jpg", "jpeg"].contains(ext), FileManager.default.fileExists(atPath: file.path) { iconFile = file }
                    }
                }
                result.append(ExtensionActivityContainer(extensionID: ext.id, containerID: containerID, title: title,
                                                         iconFile: iconFile, symbol: symbol, webviewViews: webviews, treeViews: trees))
            }
        }
        return result
    }
}
