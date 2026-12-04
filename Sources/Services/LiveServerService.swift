import Foundation
import Network
import AVFoundation
import UIKit
import CoreImage

@MainActor
public final class LiveServerService: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var port: UInt16 = 5500
    @Published public private(set) var isBackgroundKeepAliveActive: Bool = false
    @Published public private(set) var reloadVersion: Int = 1

    // Share Link Controls (Default OFF — strict owner-only 127.0.0.1 until turned ON)
    @Published public var isShareLinkEnabled: Bool = false {
        didSet {
            shareBox.setEnabled(isShareLinkEnabled)
            if !isShareLinkEnabled {
                closeNonLoopbackConnections()
                recentRemoteViewers.removeAll()
                sharedViewerCount = 0
                activePublicTunnelURL = ""
            }
            refreshLANAddress()
        }
    }
    @Published public var sharePinCode: String = "" {
        didSet {
            let digitsOnly = String(sharePinCode.filter(\.isNumber).prefix(4))
            if digitsOnly != sharePinCode {
                sharePinCode = digitsOnly
                return
            }
            shareBox.setPinCode(digitsOnly)
        }
    }
    @Published public private(set) var sharedViewerCount: Int = 0
    @Published public private(set) var lanIPAddress: String = ""
    @Published public var activePublicTunnelURL: String = ""
    @Published public var isCreatingTunnel: Bool = false

    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.cityiscoding.liveserver", qos: .userInitiated)
    private var rootDirectory: URL?
    private var silentAudioPlayer: AVAudioPlayer?
    private var recentRemoteViewers: [String: Date] = [:]
    private var hasRegisteredAudioObserver: Bool = false

    private final class ObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [NSObjectProtocol] = []

        func add(_ token: NSObjectProtocol) {
            lock.lock()
            tokens.append(token)
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            let current = tokens
            tokens.removeAll()
            lock.unlock()
            for token in current {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }

    private let observerBag = ObserverBag()

    deinit {
        observerBag.removeAll()
    }

    private final class LockedRootBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _url: URL?
        var url: URL? {
            get { lock.lock(); defer { lock.unlock() }; return _url }
            set { lock.lock(); defer { lock.unlock() }; _url = newValue }
        }
    }

    private final class VersionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Int = 1
        var value: Int {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); defer { lock.unlock() }; _value = newValue }
        }
    }

    private final class LockedShareBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _enabled: Bool = false
        private var _pinCode: String = ""
        private var _nonLoopbackConns: [ObjectIdentifier: NWConnection] = [:]

        var enabled: Bool {
            lock.lock(); defer { lock.unlock() }; return _enabled
        }
        var pinCode: String {
            lock.lock(); defer { lock.unlock() }; return _pinCode
        }
        func setEnabled(_ val: Bool) {
            lock.lock(); _enabled = val; lock.unlock()
        }
        func setPinCode(_ val: String) {
            lock.lock(); _pinCode = val; lock.unlock()
        }
        func registerNonLoopback(_ conn: NWConnection) {
            lock.lock(); _nonLoopbackConns[ObjectIdentifier(conn)] = conn; lock.unlock()
        }
        func unregister(_ conn: NWConnection) {
            lock.lock(); _nonLoopbackConns.removeValue(forKey: ObjectIdentifier(conn)); lock.unlock()
        }
        func closeAllNonLoopback() {
            lock.lock()
            let conns = Array(_nonLoopbackConns.values)
            _nonLoopbackConns.removeAll()
            lock.unlock()
            for c in conns {
                c.cancel()
            }
        }
    }

    private let rootBox = LockedRootBox()
    private let versionBox = VersionBox()
    private let shareBox = LockedShareBox()

    public var serverBaseURLString: String {
        "http://127.0.0.1:\(port)"
    }

    public var shareableLANURLString: String? {
        guard !lanIPAddress.isEmpty else { return nil }
        return "http://\(lanIPAddress):\(port)"
    }

    public init() {
        refreshLANAddress()
    }

    public func refreshLANAddress() {
        lanIPAddress = Self.discoverWiFiLANIPAddress() ?? ""
    }

    private func closeNonLoopbackConnections() {
        shareBox.closeAllNonLoopback()
    }

    public func recordRemoteViewer(host: String) {
        let now = Date()
        recentRemoteViewers[host] = now
        recentRemoteViewers = recentRemoteViewers.filter { now.timeIntervalSince($0.value) < 25 }
        let updatedCount = recentRemoteViewers.count
        if sharedViewerCount != updatedCount {
            sharedViewerCount = updatedCount
        }
    }

    public func start(serving directory: URL, preferredPort: UInt16 = 5500, keepAliveInBackground: Bool = true) {
        self.rootDirectory = directory
        self.rootBox.url = directory
        refreshLANAddress()
        if isRunning {
            notifyFileChanged()
            updateBackgroundKeepAlive(enabled: keepAliveInBackground)
            return
        }
        tryStartListener(on: preferredPort, attemptsRemaining: 10, keepAlive: keepAliveInBackground)
    }

    private func tryStartListener(on candidatePort: UInt16, attemptsRemaining: Int, keepAlive: Bool) {
        guard let nwPort = NWEndpoint.Port(rawValue: candidatePort) else { return }
        listener?.cancel()
        listener = nil
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)

            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { @MainActor in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.port = candidatePort
                        self.isRunning = true
                        self.refreshLANAddress()
                        self.updateBackgroundKeepAlive(enabled: keepAlive)
                    case .failed:
                        newListener.cancel()
                        if self.listener === newListener {
                            self.listener = nil
                        }
                        self.isRunning = false
                        if attemptsRemaining > 0 && candidatePort < 65535 {
                            self.tryStartListener(on: candidatePort + 1, attemptsRemaining: attemptsRemaining - 1, keepAlive: keepAlive)
                        }
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.handleHTTPConnection(connection)
            }

            self.listener = newListener
            newListener.start(queue: serverQueue)
        } catch {
            if attemptsRemaining > 0 && candidatePort < 65535 {
                tryStartListener(on: candidatePort + 1, attemptsRemaining: attemptsRemaining - 1, keepAlive: keepAlive)
            }
        }
    }

    public func stop() {
        closeNonLoopbackConnections()
        isShareLinkEnabled = false
        listener?.cancel()
        listener = nil
        isRunning = false
        updateBackgroundKeepAlive(enabled: false)
    }

    public func updateRootDirectory(_ directory: URL) {
        // Hot-swap root directory atomically without restarting NWListener (keeps :5500 stable!)
        self.rootDirectory = directory
        self.rootBox.url = directory
        notifyFileChanged()
    }

    public func notifyFileChanged() {
        reloadVersion += 1
        versionBox.value = reloadVersion
    }

    public func openInSafari(relativePath: String = "index.html") {
        let encoded = Self.encodeRelativePath(relativePath)
        let urlString = encoded.isEmpty ? serverBaseURLString : "http://localhost:\(port)/\(encoded)"
        if let url = URL(string: urlString) {
            UIApplication.shared.open(url)
        }
    }

    private func registerAudioInterruptionObserverIfNeeded() {
        guard !hasRegisteredAudioObserver else { return }
        hasRegisteredAudioObserver = true
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeVal = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optVal = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self,
                      let raw = typeVal,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .ended {
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optVal ?? 0)
                    if opts.contains(.shouldResume) || (self.isRunning && self.isBackgroundKeepAliveActive) {
                        self.updateBackgroundKeepAlive(enabled: true)
                    }
                }
            }
        }
        observerBag.add(token)
    }

    public func updateBackgroundKeepAlive(enabled: Bool) {
        if enabled && isRunning {
            registerAudioInterruptionObserverIfNeeded()
            if let existing = silentAudioPlayer {
                if !existing.isPlaying {
                    let session = AVAudioSession.sharedInstance()
                    // Not reset when already playback: PiP's movie mode must survive (changing it can end the window).
                    if session.category != .playback { try? session.setCategory(.playback, options: [.mixWithOthers]) }
                    try? session.setActive(true)
                    existing.play()
                }
                isBackgroundKeepAliveActive = true
                return
            }
            do {
                let session = AVAudioSession.sharedInstance()
                if session.category != .playback { try session.setCategory(.playback, options: [.mixWithOthers]) }
                try session.setActive(true)
                let wavData = Self.makeSilentWAVData()
                let player = try AVAudioPlayer(data: wavData)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.play()
                self.silentAudioPlayer = player
                self.isBackgroundKeepAliveActive = true
            } catch {
                self.isBackgroundKeepAliveActive = false
            }
        } else {
            silentAudioPlayer?.stop()
            silentAudioPlayer = nil
            observerBag.removeAll()
            hasRegisteredAudioObserver = false
            isBackgroundKeepAliveActive = false
        }
    }

    // MARK: - HTTP Request Reader & Share Gatekeeper
    nonisolated private static func endpointHostString(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let v4):
                return "\(v4)"
            case .ipv6(let v6):
                return "\(v6)"
            case .name(let name, _):
                return name
            @unknown default:
                return ""
            }
        default:
            return ""
        }
    }

    nonisolated private static func isLoopbackHost(_ rawHost: String) -> Bool {
        let cleaned = rawHost.components(separatedBy: "%").first?.lowercased() ?? ""
        return cleaned == "127.0.0.1"
            || cleaned == "::1"
            || cleaned == "0:0:0:0:0:0:0:1"
            || cleaned == "::ffff:127.0.0.1"
            || cleaned == "localhost"
    }

    nonisolated private func receiveHTTPRequest(
        on connection: NWConnection,
        accumulated: Data,
        completion: @escaping @Sendable (Data?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                completion(nil)
                return
            }
            var buffer = accumulated
            if let chunk {
                buffer.append(chunk)
            }
            if error != nil || ((chunk == nil || chunk?.isEmpty == true) && isComplete) {
                completion(buffer.isEmpty ? nil : buffer)
                return
            }
            let headerEnd = Data("\r\n\r\n".utf8)
            if buffer.range(of: headerEnd) != nil || buffer.count >= 65536 || isComplete {
                completion(buffer.isEmpty ? nil : buffer)
                return
            }
            self.receiveHTTPRequest(on: connection, accumulated: buffer, completion: completion)
        }
    }

    nonisolated private func handleHTTPConnection(_ connection: NWConnection) {
        let remoteHost = Self.endpointHostString(connection.endpoint)
        let isLocalOwner = Self.isLoopbackHost(remoteHost)

        if !isLocalOwner {
            if !shareBox.enabled {
                let deniedHTML = """
                <html><body style="font-family:-apple-system,sans-serif;background:#0f172a;color:#f8fafc;padding:2rem;">
                <h2>Cityiscoding Live Preview — Sharing Is Turned Off</h2>
                <p>Chủ dự án đã tắt liên kết chia sẻ Live Server trên ứng dụng Cityiscoding iOS.</p>
                </body></html>
                """
                let resp = Self.buildHTTPResponse(status: "403 Forbidden", contentType: "text/html; charset=utf-8", body: Data(deniedHTML.utf8), allowCORS: isLocalOwner)
                connection.start(queue: serverQueue)
                connection.send(content: resp, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            shareBox.registerNonLoopback(connection)
        }

        let timeoutWorkItem = DispatchWorkItem { [weak self, weak connection] () -> Void in
            guard let connection else { return }
            self?.shareBox.unregister(connection)
            connection.cancel()
        }
        serverQueue.asyncAfter(deadline: .now() + 10, execute: timeoutWorkItem)

        connection.start(queue: serverQueue)
        receiveHTTPRequest(on: connection, accumulated: Data()) { [weak self] data in
            timeoutWorkItem.cancel()
            guard let self else {
                connection.cancel()
                return
            }
            guard let data else {
                self.shareBox.unregister(connection)
                connection.cancel()
                return
            }
            let headerEndMarker = Data("\r\n\r\n".utf8)
            let headerData = data.range(of: headerEndMarker).map { data[..<$0.lowerBound] } ?? data[...]
            guard let requestText = String(data: headerData, encoding: .utf8) else {
                self.shareBox.unregister(connection)
                connection.cancel()
                return
            }

            if !isLocalOwner {
                if !self.shareBox.enabled {
                    let resp = Self.buildHTTPResponse(status: "403 Forbidden", contentType: "text/plain", body: Data("403 Sharing Disabled".utf8), allowCORS: isLocalOwner)
                    connection.send(content: resp, completion: .contentProcessed { _ in
                        self.shareBox.unregister(connection)
                        connection.cancel()
                    })
                    return
                }
                Task { @MainActor [weak self] in
                    self?.recordRemoteViewer(host: remoteHost.isEmpty ? "viewer" : remoteHost)
                }
            }

            let lines = requestText.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? "GET / HTTP/1.1"
            let parts = firstLine.split(separator: " ")
            let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
            let pathComps = rawPath.components(separatedBy: "?")
            let pathOnly = pathComps.first ?? "/"
            let queryStr = pathComps.count > 1 ? pathComps[1] : ""

            // Optional 4-digit PIN gate for external shared viewers (owner 127.0.0.1 always bypasses)
            let requiredPIN = self.shareBox.pinCode
            if !isLocalOwner && !requiredPIN.isEmpty {
                let expectedToken = "3012_pin=\(requiredPIN)"
                let hasValidCookie = lines.contains { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.lowercased().hasPrefix("cookie:") else { return false }
                    let rawCookies = String(trimmed.dropFirst("cookie:".count))
                    return rawCookies
                        .split(separator: ";")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .contains(expectedToken)
                }
                let queryPIN = Self.extractQueryValue(named: "pin", from: queryStr)

                if pathOnly == "/__3012_auth" || queryPIN == requiredPIN {
                    if queryPIN == requiredPIN {
                        let redirHeaders = [
                            "HTTP/1.1 302 Found",
                            "Location: /",
                            "Set-Cookie: 3012_pin=\(requiredPIN); Path=/; HttpOnly; SameSite=Lax",
                            "Content-Length: 0",
                            "Connection: close",
                            "",
                            ""
                        ].joined(separator: "\r\n")
                        connection.send(content: Data(redirHeaders.utf8), completion: .contentProcessed { _ in
                            self.shareBox.unregister(connection)
                            connection.cancel()
                        })
                        return
                    }
                }

                if !hasValidCookie {
                    let pinHTML = Self.buildPinGateHTML(wrongAttempt: queryPIN != nil && !queryPIN!.isEmpty)
                    let resp = Self.buildHTTPResponse(status: "401 Unauthorized", contentType: "text/html; charset=utf-8", body: Data(pinHTML.utf8), allowCORS: isLocalOwner)
                    connection.send(content: resp, completion: .contentProcessed { _ in
                        self.shareBox.unregister(connection)
                        connection.cancel()
                    })
                    return
                }
            }

            if pathOnly == "/__3012_version" {
                let body = Data("\(self.versionBox.value)".utf8)
                let response = Self.buildHTTPResponse(status: "200 OK", contentType: "text/plain; charset=utf-8", body: body, allowCORS: isLocalOwner)
                connection.send(content: response, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            guard let rootDir = self.rootBox.url else {
                let resp = Self.buildHTTPResponse(status: "503 Service Unavailable", contentType: "text/plain", body: Data("Workspace not mounted".utf8), allowCORS: isLocalOwner)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            let decodedPath = pathOnly.removingPercentEncoding ?? pathOnly
            let hasForbiddenDotfile = decodedPath
                .split(separator: "/", omittingEmptySubsequences: true)
                .contains { $0.hasPrefix(".") && $0 != ".well-known" }
            if hasForbiddenDotfile {
                let forbidden = Data("403 Forbidden".utf8)
                let resp = Self.buildHTTPResponse(status: "403 Forbidden", contentType: "text/plain", body: forbidden, allowCORS: isLocalOwner)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            let relative = decodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            // Prevent path traversal outside workspace root (resolving /var vs /private/var symlinks)
            let resolvedRoot = rootDir.resolvingSymlinksInPath().standardizedFileURL
            let targetURL = (relative.isEmpty ? resolvedRoot : resolvedRoot.appendingPathComponent(relative))
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let rootPath = resolvedRoot.path
            let isWithinRoot = (targetURL.path == rootPath) || targetURL.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
            guard isWithinRoot else {
                let forbidden = Data("403 Forbidden".utf8)
                let resp = Self.buildHTTPResponse(status: "403 Forbidden", contentType: "text/plain", body: forbidden, allowCORS: isLocalOwner)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            let fm = FileManager.default
            var resolvedURL = targetURL
            var isDir: ObjCBool = false
            var directoryToList: URL? = nil

            if fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), isDir.boolValue {
                let indexURL = resolvedURL.appendingPathComponent("index.html")
                if fm.fileExists(atPath: indexURL.path) {
                    resolvedURL = indexURL
                } else if let fallbackHTML = Self.firstHTMLFile(in: resolvedURL) {
                    resolvedURL = fallbackHTML
                } else {
                    directoryToList = resolvedURL
                }
            } else if relative == "index.html", !fm.fileExists(atPath: resolvedURL.path) {
                if let fallbackHTML = Self.firstHTMLFile(in: resolvedRoot) {
                    resolvedURL = fallbackHTML
                } else {
                    directoryToList = resolvedRoot
                }
            }

            if directoryToList == nil {
                resolvedURL = resolvedURL.resolvingSymlinksInPath().standardizedFileURL
                let canonicalAllowed = (resolvedURL.path == rootPath)
                    || resolvedURL.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
                guard canonicalAllowed else {
                    let forbidden = Data("403 Forbidden".utf8)
                    let resp = Self.buildHTTPResponse(status: "403 Forbidden", contentType: "text/plain", body: forbidden, allowCORS: isLocalOwner)
                    connection.send(content: resp, completion: .contentProcessed { _ in
                        self.shareBox.unregister(connection)
                        connection.cancel()
                    })
                    return
                }
            }

            if let listDir = directoryToList {
                let listingHTML = Self.buildDirectoryListingHTML(for: listDir, relativePath: relative)
                let resp = Self.buildHTTPResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(listingHTML.utf8), allowCORS: isLocalOwner)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            guard var fileData = try? Data(contentsOf: resolvedURL) else {
                let escapedRel = Self.escapeHTML(relative)
                let notFoundHTML = """
                <html><body style="font-family:sans-serif;background:#0f172a;color:#e2e8f0;padding:2rem;">
                <h2>Cityiscoding Live Server — 404 Not Found</h2>
                <p>File <code>/\(escapedRel)</code> does not exist in the current workspace.</p>
                </body></html>
                """
                let resp = Self.buildHTTPResponse(status: "404 Not Found", contentType: "text/html; charset=utf-8", body: Data(notFoundHTML.utf8), allowCORS: isLocalOwner)
                connection.send(content: resp, completion: .contentProcessed { _ in
                    self.shareBox.unregister(connection)
                    connection.cancel()
                })
                return
            }

            let ext = resolvedURL.pathExtension.lowercased()
            let mime = Self.mimeType(for: ext)
            let isHTML = (ext == "html" || ext == "htm")

            if isHTML, var htmlStr = String(data: fileData, encoding: .utf8) {
                let liveReloadSnippet = """
                <script>
                (function(){
                  let currentVer = null;
                  setInterval(async () => {
                    try {
                      const r = await fetch('/__3012_version', { cache: 'no-store' });
                      if (r.status === 403 || r.status === 401) { window.location.reload(); return; }
                      const v = await r.text();
                      if (currentVer === null) { currentVer = v; }
                      else if (v !== currentVer) { window.location.reload(); }
                    } catch (_) {}
                  }, 450);
                })();
                </script>
                """
                if let range = htmlStr.range(of: "</body>", options: .caseInsensitive) {
                    htmlStr.replaceSubrange(range, with: liveReloadSnippet + "\n</body>")
                } else {
                    htmlStr += liveReloadSnippet
                }
                fileData = Data(htmlStr.utf8)
            }

            if !isHTML, let rangeHeader = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("range:") }) {
                let rawSpec = rangeHeader.trimmingCharacters(in: .whitespaces).dropFirst("range:".count).trimmingCharacters(in: .whitespaces).lowercased()
                if rawSpec.hasPrefix("bytes=") {
                    let byteSpec = String(rawSpec.dropFirst("bytes=".count))
                    let firstRange = byteSpec.split(separator: ",").first.map(String.init) ?? byteSpec
                    let bounds = firstRange.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    let total = fileData.count
                    if total == 0 {
                        let resp = Self.buildHTTPResponse(
                            status: "416 Range Not Satisfiable",
                            contentType: "text/plain",
                            body: Data(),
                            allowCORS: isLocalOwner,
                            extraHeaders: ["Content-Range: bytes */0", "Accept-Ranges: bytes"]
                        )
                        connection.send(content: resp, completion: .contentProcessed { _ in
                            self.shareBox.unregister(connection)
                            connection.cancel()
                        })
                        return
                    }
                    if bounds.count == 2 {
                        let startStr = bounds[0].trimmingCharacters(in: .whitespaces)
                        let endStr = bounds[1].trimmingCharacters(in: .whitespaces)
                        var parsedRange: ClosedRange<Int>? = nil
                        if startStr.isEmpty, let suffixLen = Int(endStr), suffixLen > 0 {
                            let start = max(0, total - suffixLen)
                            parsedRange = start...(total - 1)
                        } else if let start = Int(startStr), start >= 0, start < total {
                            let end = endStr.isEmpty ? (total - 1) : min(total - 1, Int(endStr) ?? (total - 1))
                            if start <= end {
                                parsedRange = start...end
                            }
                        }
                        if let r = parsedRange {
                            let slice = Data(fileData[r.lowerBound...r.upperBound])
                            let resp = Self.buildHTTPResponse(
                                status: "206 Partial Content",
                                contentType: mime,
                                body: slice,
                                allowCORS: isLocalOwner,
                                extraHeaders: [
                                    "Accept-Ranges: bytes",
                                    "Content-Range: bytes \(r.lowerBound)-\(r.upperBound)/\(total)"
                                ]
                            )
                            connection.send(content: resp, completion: .contentProcessed { _ in
                                self.shareBox.unregister(connection)
                                connection.cancel()
                            })
                            return
                        } else {
                            let resp = Self.buildHTTPResponse(
                                status: "416 Range Not Satisfiable",
                                contentType: "text/plain",
                                body: Data(),
                                allowCORS: isLocalOwner,
                                extraHeaders: ["Content-Range: bytes */\(total)", "Accept-Ranges: bytes"]
                            )
                            connection.send(content: resp, completion: .contentProcessed { _ in
                                self.shareBox.unregister(connection)
                                connection.cancel()
                            })
                            return
                        }
                    }
                }
            }

            let response = Self.buildHTTPResponse(
                status: "200 OK",
                contentType: mime,
                body: fileData,
                allowCORS: isLocalOwner,
                extraHeaders: isHTML ? [] : ["Accept-Ranges: bytes"]
            )
            connection.send(content: response, completion: .contentProcessed { _ in
                self.shareBox.unregister(connection)
                connection.cancel()
            })
        }
    }

    nonisolated private static func extractQueryValue(named key: String, from query: String) -> String? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && String(kv[0]) == key {
                return String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return nil
    }

    nonisolated private static func buildPinGateHTML(wrongAttempt: Bool) -> String {
        """
        <!DOCTYPE html>
        <html lang="vi">
        <head>
          <meta charset="UTF-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>Cityiscoding Live Preview — Nhập mã PIN</title>
          <style>
            body { margin:0; min-height:100vh; display:grid; place-items:center; background:#0f172a; color:#f8fafc; font-family:-apple-system,sans-serif; padding:20px; }
            form { max-width:340px; width:100%; background:#1e293b; border:1px solid #334155; border-radius:16px; padding:24px; text-align:center; }
            input { width:100%; box-sizing:border-box; font-size:20px; text-align:center; letter-spacing:8px; padding:12px; border-radius:10px; border:1px solid #475569; background:#0f172a; color:#fff; margin:12px 0; }
            button { width:100%; padding:12px; border-radius:10px; border:0; background:#2563eb; color:#fff; font-weight:700; font-size:15px; cursor:pointer; }
            .err { color:#f87171; font-size:13px; margin-bottom:8px; }
          </style>
        </head>
        <body>
          <form method="GET" action="/__3012_auth">
            <h3>Cityiscoding Live Preview</h3>
            <p style="font-size:13px;color:#94a3b8;">Nhập mã PIN 4 số từ chủ dự án để xem.</p>
            \(wrongAttempt ? "<div class='err'>Sai mã PIN, vui lòng thử lại.</div>" : "")
            <input name="pin" type="password" inputmode="numeric" maxlength="4" placeholder="••••" autofocus required />
            <button type="submit">Mở Preview</button>
          </form>
        </body>
        </html>
        """
    }

    nonisolated public static func discoverWiFiLANIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                &hostname, socklen_t(hostname.count),
                                nil, socklen_t(0), NI_NUMERICHOST)
                    let ip = String(cString: hostname)
                    if !ip.isEmpty && !ip.hasPrefix("127.") {
                        address = ip
                        if name == "en0" { break }
                    }
                }
            }
        }
        return address
    }

    public static func generateQRCodeImage(from text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    nonisolated public static func encodeRelativePath(_ relativePath: String) -> String {
        let segments = relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { seg -> String in
                let s = String(seg)
                return s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s
            }
        return segments.joined(separator: "/")
    }

    nonisolated private static func firstHTMLFile(in directory: URL) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return entries
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .first { url in
                let ext = url.pathExtension.lowercased()
                return ext == "html" || ext == "htm"
            }
    }

    nonisolated private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    nonisolated private static func buildDirectoryListingHTML(for directory: URL, relativePath: String) -> String {
        let entries = ((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []).sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

        let baseRel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let listItems: String = entries.map { url in
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let display = isDir ? "\(name)/" : name
            let hrefRel = baseRel.isEmpty ? name : "\(baseRel)/\(name)"
            let hrefEncoded = "/" + encodeRelativePath(hrefRel)
            let escapedDisplay = escapeHTML(display)
            return "<li><a href=\"\(hrefEncoded)\">\(escapedDisplay)</a></li>"
        }.joined(separator: "\n")

        let titlePath = escapeHTML(baseRel.isEmpty ? "/" : "/\(baseRel)")
        return """
        <!DOCTYPE html>
        <html lang="vi">
        <head>
          <meta charset="UTF-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>Cityiscoding Live Server — \(titlePath)</title>
          <style>
            body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0f172a; color: #e2e8f0; padding: 1.5rem; line-height: 1.6; }
            h2 { color: #10b981; margin-bottom: 0.5rem; }
            ul { list-style: none; padding: 0; }
            li { margin: 0.4rem 0; }
            a { color: #38bdf8; text-decoration: none; font-family: monospace; font-size: 1rem; }
          </style>
        </head>
        <body>
          <h2>Cityiscoding Live Server — \(titlePath)</h2>
          <p>Không có tệp <code>index.html</code>. Chọn tệp trong thư mục:</p>
          <ul>\(listItems.isEmpty ? "<li><em>(Thư mục trống)</em></li>" : listItems)</ul>
        </body>
        </html>
        """
    }

    nonisolated private static func buildHTTPResponse(
        status: String,
        contentType: String,
        body: Data,
        allowCORS: Bool = false,
        extraHeaders: [String] = []
    ) -> Data {
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store, no-cache, must-revalidate"
        ]
        if allowCORS {
            headerLines.append("Access-Control-Allow-Origin: *")
        }
        headerLines.append(contentsOf: extraHeaders)
        headerLines.append("Connection: close")
        headerLines.append("")
        headerLines.append("")
        let headers = headerLines.joined(separator: "\r\n")
        var full = Data(headers.utf8)
        full.append(body)
        return full
    }

    nonisolated private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "ts", "tsx", "jsx": return "text/plain; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "pdf": return "application/pdf"
        case "xml": return "application/xml; charset=utf-8"
        case "wasm": return "application/wasm"
        default: return "text/plain; charset=utf-8"
        }
    }

    private static func makeSilentWAVData() -> Data {
        let sampleRate: UInt32 = 8000
        let numSamples: UInt32 = 8000
        let dataSize: UInt32 = numSamples * 2
        let riffSize: UInt32 = 36 + dataSize

        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(withUnsafeBytes(of: riffSize.littleEndian) { Data($0) })
        data.append(contentsOf: "WAVEfmt ".utf8)
        let fmtSize: UInt32 = 16
        let audioFormat: UInt16 = 1
        let numChannels: UInt16 = 1
        let byteRate: UInt32 = sampleRate * 2
        let blockAlign: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        data.append(withUnsafeBytes(of: fmtSize.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: audioFormat.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: numChannels.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: blockAlign.littleEndian) { Data($0) })
        data.append(withUnsafeBytes(of: bitsPerSample.littleEndian) { Data($0) })
        data.append(contentsOf: "data".utf8)
        data.append(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
