import AVFoundation
import AVKit
import Combine
import CoreText
import UIKit

extension Notification.Name {
    /// The PiP window's "back to the app" button. userInfo: "terminal" (UUID) when it showed a terminal tab, "agent"
    /// (true) when it showed the agent.
    static let cityiscodingPiPRestore = Notification.Name("cityiscoding.pipRestore")
}

/// Floating Picture-in-Picture window (like YouTube's on iOS) that keeps the live terminal output on screen while the
/// user is in another app. iOS only allows PiP for video, so the window plays a "video" whose frames are drawn here
/// (progress, every terminal tab, the agent) through `AVSampleBufferDisplayLayer` (iOS 15+).
///
/// iOS gives a PiP window no touch or keyboard input; its own buttons drive it: ⏮ / ⏭ switch pages, ⏯ freezes or
/// resumes the picture, "back to the app" opens the app on the page shown (that terminal tab, or the agent).
///
/// Once open, the window stays open across app switches until the user closes it (unless "close when returning" is on).
/// It used to be closed on every return to the app, even for Control Center or an alert, and opening it again when the
/// app was left relies on `canStartPictureInPictureAutomaticallyFromInline`, which iOS does not guarantee for sample
/// buffer sources: that is how it got lost. While it is open with the app in the background a silent audio loop keeps
/// the app running, so the frames keep coming. Every step is written to the diagnostic log ("pip").
@MainActor
public final class AppPiPService: NSObject, ObservableObject {
    public static let shared = AppPiPService()

    @Published public private(set) var isActive = false
    @Published public private(set) var isReady = false
    @Published public private(set) var statusText = ""
    /// Start PiP automatically when the user leaves the app.
    @Published public var autoEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoEnabled, forKey: Keys.auto)
            applyAutoStart()
            if autoEnabled { armIfNeeded() }
        }
    }
    /// Only auto-start while JIT is active (the request was "PiP when using JIT").
    @Published public var requireJIT: Bool {
        didSet {
            UserDefaults.standard.set(requireJIT, forKey: Keys.requireJIT)
            applyAutoStart()
            armIfNeeded()
        }
    }
    /// Without `.mixWithOthers` iOS treats Cityiscoding as a real media app (more likely to allow PiP) but pauses other audio.
    @Published public var preferPiP: Bool {
        didSet {
            UserDefaults.standard.set(preferPiP, forKey: Keys.preferPiP)
            if controller != nil { configureAudioSession() }
        }
    }
    /// Close the window when the user comes back to the app from another one (YouTube-style). Off by default: then the
    /// window is never lost by switching apps.
    @Published public var closeOnReturn: Bool {
        didSet { UserDefaults.standard.set(closeOnReturn, forKey: Keys.closeOnReturn) }
    }

    private enum Keys {
        static let auto = "3012.pip.auto"
        static let requireJIT = "3012.pip.requireJIT"
        static let preferPiP = "3012.pip.preferPiP"
        static let closeOnReturn = "3012.pip.closeOnReturn"
    }

    public var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let hostView = UIView()
    private var controller: AVPictureInPictureController?
    private var proxy: PiPProxy?
    private var possibleObservation: NSKeyValueObservation?
    private var jitSubscription: AnyCancellable?
    private var jitEnabledHint = false
    private var frameTimer: Timer?
    private var started = false
    private let frameSize = CGSize(width: 800, height: 450)
    /// Frame timer while the window is open: changes show within half a second (frames are drawn only on changes).
    private static let liveInterval: TimeInterval = 0.5

    /// The app went to the background since it was last active (Control Center, alerts and the app switcher only make
    /// it inactive).
    private var inBackground = false
    /// Between iOS's "will start" and "did start" / "failed".
    private var starting = false
    /// The next start comes from the PiP button, not from leaving the app.
    private var manualStartRequested = false
    private var startedAutomatically = false
    private var activeSince: Date?
    private var framesDrawn = 0
    /// Audio session + silent keep-alive player, worked on off the main thread (`PiPAudio`).
    private lazy var audio: PiPAudio = {
        let audio = PiPAudio()
        audio.onError = { [weak self] text in Task { @MainActor in self?.log(text, level: "warning") } }
        return audio
    }()
    private lazy var silentWAV = LocalDaemonService.makeSilentWAVData()
    private var keepAliveOn = false
    /// When the window's "back to the app" button was tapped (for the time it took to be back, in the log).
    private var restoreTappedAt: Date?
    private var restoring = false
    private var rearmTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var autoStartCheck: Task<Void, Never>?
    private var pendingStart: Task<Void, Never>?
    private var loggedPossible = false
    private var layerFailureLogged = false
    /// iOS not opening the window by itself is logged once, then at most every ten minutes with a count.
    private var autoStartMisses = 0
    private var lastAutoStartMissLog = Date.distantPast

    private override init() {
        let defaults = UserDefaults.standard
        autoEnabled = (defaults.object(forKey: Keys.auto) as? Bool) ?? true
        requireJIT = (defaults.object(forKey: Keys.requireJIT) as? Bool) ?? true
        preferPiP = (defaults.object(forKey: Keys.preferPiP) as? Bool) ?? false
        closeOnReturn = (defaults.object(forKey: Keys.closeOnReturn) as? Bool) ?? false
        super.init()
    }

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("pip", text, level: level)
    }

    // MARK: - Lifecycle

    /// Call once at launch.
    public func start() {
        guard !started else { return }
        started = true
        jitEnabledHint = JITStatusService.shared.isEnabled
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didBecomeActive() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.log("foreground transition began") }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.willResignActive() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didEnterBackground() }
        }
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in self?.audioInterrupted(raw) }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.mediaServicesReset() }
        }
        // `@Published` emits before the value changes, so use the value that is passed along.
        jitSubscription = JITStatusService.shared.$state.sink { [weak self] state in
            let enabled = state == .debugged || state == .entitled
            Task { @MainActor in
                guard let self else { return }
                self.jitEnabledHint = enabled
                self.applyAutoStart()
                self.armIfNeeded()
            }
        }
    }

    private func didBecomeActive() {
        if let tapped = restoreTappedAt {
            restoreTappedAt = nil
            let seconds = Date().timeIntervalSince(tapped)
            if seconds < 30 {
                log(String(format: "app active %.2f s after the window's back button", seconds), level: seconds > 2 ? "warning" : "info")
            }
        }
        let returning = inBackground
        inBackground = false
        autoStartCheck?.cancel()
        endBackgroundTask()
        // In the foreground the app runs anyway.
        stopKeepAlive()
        if isActive, returning, closeOnReturn {
            log("closed on return to the app (setting)")
            controller?.stopPictureInPicture()
        }
        guard shouldAutoStart else { return }
        // Let AVKit finish its return transition before touching its source or audio session again.
        rearmTask?.cancel()
        rearmTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, !self.restoring else { return }
            self.armIfNeeded()
        }
    }

    private func willResignActive() {
        rearmTask?.cancel()
        guard !restoring, controller != nil, shouldAutoStart || isActive else { return }
        configureAudioSession()
        renderFrame(force: true)
        startFrameTimer(interval: isActive ? Self.liveInterval : 1)
    }

    private func didEnterBackground() {
        inBackground = true
        if isActive || starting {
            startKeepAlive()
            return
        }
        guard controller != nil, shouldAutoStart else {
            stopFrameTimer()
            return
        }
        // iOS decides now whether to open the window by itself: keep the frames coming meanwhile, then report.
        beginBackgroundTask()
        let possible = controller?.isPictureInPicturePossible ?? false
        autoStartCheck?.cancel()
        autoStartCheck = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            if self.inBackground, !self.isActive, !self.starting {
                self.autoStartMissed(possible: possible)
                self.stopFrameTimer()
            }
            self.endBackgroundTask()
        }
    }

    private func autoStartMissed(possible: Bool) {
        autoStartMisses += 1
        statusText = "iOS không tự mở PiP khi rời app: bấm nút PiP (thanh tab terminal) trước khi rời app, cửa sổ sẽ ở lại khi chuyển app."
        guard Date().timeIntervalSince(lastAutoStartMissLog) > 600 else { return }
        lastAutoStartMissLog = Date()
        log("iOS did not open the window by itself on leaving the app (\(autoStartMisses)x since last report; possible=\(possible), \(Self.audioSummary()))",
            level: "warning")
        autoStartMisses = 0
    }

    private var shouldAutoStart: Bool {
        autoEnabled && (!requireJIT || jitEnabledHint)
    }

    private func applyAutoStart() {
        controller?.canStartPictureInPictureAutomaticallyFromInline = shouldAutoStart
        // Nothing to feed while neither an automatic start is wanted nor a window is open.
        if !shouldAutoStart, !isActive { stopFrameTimer() }
    }

    /// Builds the controller and starts feeding frames so iOS considers PiP "possible" before the app is left.
    /// Only while the automatic start is wanted (switch on, and JIT active when "only with JIT" is set), so users
    /// who never use PiP pay nothing for it. The manual button builds everything on demand.
    private func armIfNeeded() {
        guard !restoring, shouldAutoStart, isSupported, UIApplication.shared.applicationState == .active else { return }
        guard ensureController() != nil else { return }
        configureAudioSession()
        // Armed only: one frame now and a slow keep-alive; frames are drawn only when something changed.
        renderFrame(force: true)
        if !isActive { startFrameTimer(interval: 5) }
    }

    // MARK: - Manual control

    /// Start (or stop) PiP right now. Must come from a user action.
    public func toggleNow() {
        guard isSupported else {
            statusText = "Thiết bị/iOS này không hỗ trợ PiP."
            return
        }
        guard let controller = ensureController() else {
            statusText = "Chưa mở được PiP: cửa sổ app chưa sẵn sàng, thử lại."
            log("no window to host the PiP layer", level: "warning")
            return
        }
        if controller.isPictureInPictureActive {
            log("closed from the app")
            controller.stopPictureInPicture()
            return
        }
        configureAudioSession()
        renderFrame(force: true)
        startFrameTimer(interval: 1)
        manualStartRequested = true
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            statusText = "Đang mở PiP…"
            return
        }
        // A new controller becomes possible once its first frame is on the layer (well under a second).
        statusText = "Đang chuẩn bị PiP…"
        pendingStart?.cancel()
        pendingStart = Task { @MainActor in
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
                if controller.isPictureInPicturePossible {
                    controller.startPictureInPicture()
                    self.statusText = "Đang mở PiP…"
                    return
                }
            }
            self.manualStartRequested = false
            self.statusText = "PiP chưa sẵn sàng — thử lại sau vài giây."
            self.log("not possible 3 s after the button (\(Self.audioSummary()))", level: "warning")
        }
    }

    // MARK: - Controller

    private func ensureController() -> AVPictureInPictureController? {
        if let controller {
            // The window the layer lived in can be replaced (scene reconnects): the layer must stay on screen.
            if hostView.window == nil {
                hostView.removeFromSuperview()
                attachHostView()
            }
            return controller
        }
        guard isSupported else { return nil }
        configureAudioSession()
        attachHostView()
        guard hostView.window != nil else { return nil }

        let proxy = PiPProxy()
        proxy.onWillStart = { [weak self] in Task { @MainActor in self?.pipWillStart() } }
        proxy.onStart = { [weak self] in Task { @MainActor in self?.pipDidStart() } }
        proxy.onStop = { [weak self] in Task { @MainActor in self?.pipDidStop() } }
        proxy.onFail = { [weak self] domain, code, message in Task { @MainActor in self?.pipFailed(domain: domain, code: code, message: message) } }
        proxy.onSkip = { [weak self] forward in Task { @MainActor in self?.turnPage(forward: forward) } }
        proxy.onPlaying = { [weak self] playing in Task { @MainActor in self?.setPaused(!playing) } }
        proxy.onRestore = { [weak self] completion in
            Task { @MainActor in
                guard let self else { completion(false); return }
                self.restoreApp(completion: completion)
            }
        }
        self.proxy = proxy

        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: proxy)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = proxy
        // Skip buttons on: they switch the window's pages (progress / each terminal tab / agent).
        pip.requiresLinearPlayback = false
        pip.canStartPictureInPictureAutomaticallyFromInline = shouldAutoStart
        controller = pip
        log("controller ready (auto start \(shouldAutoStart ? "on" : "off"), \(Self.audioSummary()))")

        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in self?.possibleChanged(possible) }
        }
        renderFrame(force: true)
        return pip
    }

    private func possibleChanged(_ possible: Bool) {
        isReady = possible
        if possible, !loggedPossible {
            loggedPossible = true
            log("possible")
        }
    }

    /// Playback / movie playback (what iOS wants before it calls a sample-buffer PiP "possible"), set on the audio
    /// queue: `setCategory` / `setActive` block until the media server answers, which on the way back from the PiP
    /// window (the window closing, the app coming back, keep-alive stopping, all at once) held the main thread.
    private func configureAudioSession() {
        audio.configure(mixWithOthers: !preferPiP)
    }

    private static func audioSummary() -> String {
        let session = AVAudioSession.sharedInstance()
        return "audio \(session.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: ""))/"
            + session.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
            + (session.categoryOptions.contains(.mixWithOthers) ? " mix" : "")
            + (session.isOtherAudioPlaying ? ", other audio playing" : "")
    }

    private func audioInterrupted(_ raw: UInt?) {
        guard let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        guard isActive || (controller != nil && shouldAutoStart) else { return }
        switch type {
        case .began:
            log("audio session interrupted")
        case .ended:
            if keepAliveOn { audio.resumeKeepAlive(mixWithOthers: !preferPiP) } else { configureAudioSession() }
            log("audio session back after the interruption")
        @unknown default:
            break
        }
    }

    private func mediaServicesReset() {
        guard controller != nil else { return }
        log("media services were reset: audio session set up again", level: "warning")
        configureAudioSession()
        if keepAliveOn {
            stopKeepAlive()
            startKeepAlive()
        }
    }

    /// The layer must live in the window hierarchy or iOS never reports PiP as possible; it is practically invisible.
    private func attachHostView() {
        guard hostView.superview == nil else { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { ($0.activationState == .foregroundActive ? 0 : 1) < ($1.activationState == .foregroundActive ? 0 : 1) }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first(where: { !$0.isHidden }) else { return }
        hostView.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        hostView.alpha = 0.01
        hostView.isUserInteractionEnabled = false
        displayLayer.frame = hostView.bounds
        displayLayer.videoGravity = .resizeAspect
        if displayLayer.superlayer == nil { hostView.layer.addSublayer(displayLayer) }
        window.insertSubview(hostView, at: 0)
    }

    // MARK: - Window events

    private func pipWillStart() {
        starting = true
        startedAutomatically = !manualStartRequested
        manualStartRequested = false
        pendingStart?.cancel()
        startFrameTimer(interval: Self.liveInterval)
        if inBackground { startKeepAlive() }
    }

    private func pipDidStart() {
        starting = false
        isActive = true
        activeSince = Date()
        framesDrawn = 0
        autoStartCheck?.cancel()
        statusText = "PiP đang chạy: ⏮ ⏭ đổi trang, ⏯ dừng / tiếp, nút về app mở đúng trang đang xem."
        startFrameTimer(interval: Self.liveInterval)
        renderFrame(force: true)
        if inBackground || UIApplication.shared.applicationState == .background { startKeepAlive() }
        endBackgroundTask()
        log("started " + (startedAutomatically ? "by iOS on leaving the app" : "from the button") + " (\(pageName))")
    }

    private func pipFailed(domain: String, code: Int, message: String) {
        starting = false
        manualStartRequested = false
        statusText = "PiP lỗi: " + message
        log("failed to start: \(domain) \(code) \(message) (\(Self.audioSummary()))", level: "warning")
        stopKeepAlive()
        endBackgroundTask()
        if UIApplication.shared.applicationState == .active, shouldAutoStart {
            startFrameTimer(interval: 5)
        } else {
            stopFrameTimer()
        }
    }

    private func pipDidStop() {
        let seconds = activeSince.map { Int(Date().timeIntervalSince($0)) } ?? 0
        log("closed after \(seconds) s, \(framesDrawn) frames")
        isActive = false
        restoring = false
        starting = false
        activeSince = nil
        statusText = ""
        paused = false
        proxy?.paused = false
        stopKeepAlive()
        if UIApplication.shared.applicationState == .active, shouldAutoStart {
            startFrameTimer(interval: 5)
        } else {
            stopFrameTimer()
        }
    }

    /// "Back to the app": the app opens on what the window showed.
    private func restoreApp(completion: @escaping (Bool) -> Void) {
        restoring = true
        stopFrameTimer()
        rearmTask?.cancel()
        var info: [String: Any] = [:]
        switch currentPage {
        case .terminal(let id): info["terminal"] = id
        case .agent: info["agent"] = true
        case .overview: break
        }
        restoreTappedAt = Date()
        log("back to the app from the window (\(pageName))")
        NotificationCenter.default.post(name: .cityiscodingPiPRestore, object: nil, userInfo: info)
        // The notification's UI mutations must run before AVKit tears down PiP. Never wait synchronously for
        // scene activation here: AVKit needs this completion to finish the transition that activates the scene.
        DispatchQueue.main.async { [weak self] in
            self?.log("restore UI prepared; completing AVKit handoff")
            completion(true)
        }
    }

    // MARK: - Keeping the app running while the window is open

    private func startKeepAlive() {
        guard !keepAliveOn else { return }
        keepAliveOn = true
        audio.startKeepAlive(wav: silentWAV, mixWithOthers: !preferPiP)
    }

    private func stopKeepAlive() {
        guard keepAliveOn else { return }
        keepAliveOn = false
        audio.stopKeepAlive()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "3012.PiPAutoStart") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Frames

    /// What one frame shows. Frames are drawn only when this changes (plus a keep-alive), and off the main thread:
    /// a new bitmap with the whole terminal re-read twice a second on the main thread is what made the app slow
    /// while PiP was armed or open.
    struct Snapshot: Equatable {
        var header = ""
        var jitOn = false
        var pageTitle = ""
        var pageNumber = 1
        var pageCount = 1
        /// 0 progress, 1 a terminal tab, 2 the agent.
        var kind = 0
        var paused = false
        var tasks: [Item] = []
        var lines: [String] = []

        struct Item: Equatable {
            var title: String
            var detail: String
            var fraction: Double?
            var failed = false
        }
    }

    /// Pages switched with the window's skip buttons: what is running, every terminal tab, the agent.
    enum Page: Equatable {
        case overview
        case terminal(UUID)
        case agent
    }

    private var currentPage: Page = .overview
    private var paused = false
    private var lastSnapshot: Snapshot?
    private var lastEnqueue = Date.distantPast
    private var transcriptCache: (session: UUID?, revision: Int, lines: [String]) = (nil, -1, [])
    private let renderQueue = DispatchQueue(label: "3012.pip.render", qos: .userInitiated)
    /// Used on `renderQueue` only.
    private let frameFactory = PiPFrameFactory()
    private var rendering = false
    private var pendingForcedFrame = false

    private func pages() -> [Page] {
        let tabs: [Page] = AlpineTerminalManager.shared.sessions.prefix(6).map { Page.terminal($0.id) }
        return [Page.overview] + tabs + [Page.agent]
    }

    private var pageName: String {
        switch currentPage {
        case .overview: return "progress page"
        case .terminal: return "terminal page"
        case .agent: return "agent page"
        }
    }

    private func startFrameTimer(interval: TimeInterval) {
        if let frameTimer, frameTimer.isValid, frameTimer.timeInterval == interval { return }
        frameTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderFrame() }
        }
        timer.tolerance = interval * 0.3
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    /// Next / previous page (the window's skip buttons).
    fileprivate func turnPage(forward: Bool) {
        let all = pages()
        let index = all.firstIndex(of: currentPage) ?? 0
        currentPage = all[(index + (forward ? 1 : all.count - 1)) % all.count]
        renderFrame(force: true)
    }

    /// Pause freezes the window on the current frame; play resumes live updates.
    fileprivate func setPaused(_ value: Bool) {
        paused = value
        renderFrame(force: true)
    }

    private func renderFrame(force: Bool = false) {
        // Even forced frames must respect the single in-flight limit. A transition may stall the renderer;
        // accumulating forced frames behind it retains pixel buffers and competes with UI restoration.
        guard !restoring else { return }
        guard !rendering else {
            pendingForcedFrame = pendingForcedFrame || force
            return
        }
        let snapshot = makeSnapshot()
        // Unchanged: nothing to draw, except a frame every few seconds so iOS keeps the "video" alive.
        if !force, snapshot == lastSnapshot, Date().timeIntervalSince(lastEnqueue) < 4 { return }
        if paused, !force, lastSnapshot != nil { return }
        // Never queue frames behind a slow one.
        lastSnapshot = snapshot
        lastEnqueue = Date()
        rendering = true
        let layer = displayLayer
        let size = frameSize
        let factory = frameFactory
        renderQueue.async { [weak self] in
            var failure: String?
            if let buffer = factory.makeSampleBuffer(size: size, draw: { canvas in Self.drawHUD(snapshot, on: canvas) }) {
                failure = Self.enqueue(buffer, on: layer)
            }
            Task { @MainActor in
                guard let self else { return }
                self.rendering = false
                self.framesDrawn += 1
                if self.pendingForcedFrame {
                    self.pendingForcedFrame = false
                    self.renderFrame(force: true)
                }
                if let failure, !self.layerFailureLogged {
                    self.layerFailureLogged = true
                    self.log("display layer failed, flushed: \(failure)", level: "warning")
                } else if failure == nil {
                    self.layerFailureLogged = false
                }
            }
        }
    }

    /// Enqueues on the layer's renderer (iOS 17+) or the layer; a failed renderer is flushed first. Returns the
    /// failure that was cleared, if any. Runs on the render queue.
    nonisolated private static func enqueue(_ buffer: CMSampleBuffer, on layer: AVSampleBufferDisplayLayer) -> String? {
        var failure: String?
        if #available(iOS 17.0, *) {
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed {
                failure = renderer.error?.localizedDescription ?? "unknown"
                renderer.flush()
            }
            if renderer.isReadyForMoreMediaData { renderer.enqueue(buffer) }
        } else {
            if layer.status == .failed {
                failure = layer.error?.localizedDescription ?? "unknown"
                layer.flush()
            }
            if layer.isReadyForMoreMediaData { layer.enqueue(buffer) }
        }
        return failure
    }

    private func makeSnapshot() -> Snapshot {
        var snapshot = Snapshot()
        snapshot.jitOn = JITStatusService.shared.isEnabled
        snapshot.paused = paused
        let processes = AlpineRuntimeService.shared.activeProcessCount
        // Minutes only: a seconds clock made every frame different.
        snapshot.header = (snapshot.jitOn ? "JIT ON" : "JIT OFF") + "   " + String(processes) + " proc   " + Self.clockFormatter.string(from: Date())
        let all = pages()
        if !all.contains(currentPage) { currentPage = .overview }
        snapshot.pageCount = all.count
        snapshot.pageNumber = (all.firstIndex(of: currentPage) ?? 0) + 1
        let manager = AlpineTerminalManager.shared
        switch currentPage {
        case .overview:
            snapshot.kind = 0
            snapshot.pageTitle = "Tiến trình"
            snapshot.tasks = currentTasks()
            // Every task with its progress, then the last lines of the selected terminal underneath.
            snapshot.lines = terminalLines(manager.selectedSession, limit: max(0, 11 - snapshot.tasks.count * 2))
        case .terminal(let id):
            snapshot.kind = 1
            let session = manager.sessions.first { $0.id == id }
            snapshot.pageTitle = "Terminal · " + (session?.title ?? "")
            snapshot.lines = terminalLines(session, limit: 15)
        case .agent:
            snapshot.kind = 2
            snapshot.pageTitle = "Agent"
            snapshot.lines = agentLines(limit: 13)
        }
        return snapshot
    }

    /// What the app is doing right now, each with its progress when it is known.
    private func currentTasks() -> [Snapshot.Item] {
        var tasks: [Snapshot.Item] = []
        let setup = VMGuestSetup.shared
        if setup.phase.isWorking {
            let elapsed = setup.startedAt.map { " · " + Self.duration(Date().timeIntervalSince($0)) } ?? ""
            tasks.append(.init(title: "Thiết lập máy ảo", detail: setup.step + elapsed, fraction: nil))
        } else if case .failed(let reason) = setup.phase {
            tasks.append(.init(title: "Thiết lập máy ảo lỗi", detail: reason, fraction: nil, failed: true))
        }
        let provisioner = AlpineProvisioner.shared
        if provisioner.isRunning {
            let elapsed = provisioner.startedAt.map { " · " + Self.duration(Date().timeIntervalSince($0)) } ?? ""
            tasks.append(.init(title: "Cài gói thư viện", detail: provisioner.currentItem + elapsed, fraction: provisioner.progress))
        }
        if let clone = GitService.current?.cloneStatus {
            tasks.append(.init(title: "Clone " + clone.repo, detail: clone.error ?? ([clone.stage, clone.detail].filter { !$0.isEmpty }.joined(separator: " · ")),
                               fraction: clone.fraction, failed: clone.error != nil))
        }
        if let agent = AIAgentService.current, agent.isThinking {
            tasks.append(.init(title: "Agent", detail: agent.activityStatus.isEmpty ? "Đang trả lời…" : agent.activityStatus, fraction: nil))
        }
        let vms = VirtualMachineService.shared
        if !vms.busyMessage.isEmpty {
            tasks.append(.init(title: "Máy ảo", detail: vms.busyMessage, fraction: nil))
        }
        return Array(tasks.prefix(5))
    }

    /// A terminal tab's last lines, re-read only when that tab printed something.
    private func terminalLines(_ session: AlpineTerminalSession?, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        guard let session else {
            return ["Chưa mở terminal.", "Mở tab Terminal để xem output tại đây."]
        }
        if transcriptCache.session != session.id || transcriptCache.revision != session.outputRevision {
            let lines = session.transcriptTail(maxLines: 18, maxChars: 4000).components(separatedBy: "\n")
            transcriptCache = (session: Optional(session.id), revision: session.outputRevision, lines: Array(lines.suffix(18)))
        }
        return Array(transcriptCache.lines.suffix(limit))
    }

    private func agentLines(limit: Int) -> [String] {
        guard let agent = AIAgentService.current,
              let last = agent.messages.last(where: { $0.role == .assistant }) else { return ["Chưa có trả lời của agent."] }
        let lines = last.text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return Array(lines.suffix(limit))
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// The frame: header, page row, task rows with progress bars, text lines, the controls hint. Runs on the render
    /// queue, so it draws with CoreGraphics / CoreText only.
    nonisolated private static func drawHUD(_ snapshot: Snapshot, on canvas: PiPCanvas) {
        let rect = canvas.bounds
        canvas.fill(rect, PiPCanvas.rgb(0.055, 0.063, 0.09))
        let white = PiPCanvas.rgb(1, 1, 1)
        let dim = PiPCanvas.rgb(0.75, 0.75, 0.75)
        let faint = PiPCanvas.rgb(0.5, 0.52, 0.56)
        let accent = PiPCanvas.rgb(0.25, 0.6, 1)
        let orange = PiPCanvas.rgb(1, 0.6, 0.1)

        canvas.text(AppBrand.name, x: 20, y: 12, size: 24, bold: true, color: white, width: 300)
        let badgeColor = snapshot.jitOn ? PiPCanvas.rgb(0.3, 0.85, 0.5) : orange
        let badgeWidth = canvas.width(of: snapshot.header, size: 18, bold: true)
        canvas.text(snapshot.header, x: rect.width - badgeWidth - 20, y: 15, size: 18, bold: true, color: badgeColor, width: badgeWidth + 4)

        // Page row: "‹ 2/5 ›  Terminal · Alpine 1" (⏮ / ⏭ switch pages).
        let counter = "‹ \(snapshot.pageNumber)/\(snapshot.pageCount) ›"
        canvas.text(counter, x: 20, y: 50, size: 16, bold: true, color: accent, width: 120)
        let titleX = 20 + canvas.width(of: counter, size: 16, bold: true) + 14
        let pausedLabel = snapshot.paused ? "⏸ đã dừng cập nhật" : ""
        let pausedWidth = pausedLabel.isEmpty ? 0 : canvas.width(of: pausedLabel, size: 16) + 16
        canvas.text(snapshot.pageTitle, x: titleX, y: 50, size: 16, bold: true, color: white, width: rect.width - titleX - pausedWidth - 20)
        if !pausedLabel.isEmpty {
            canvas.text(pausedLabel, x: rect.width - pausedWidth - 4, y: 50, size: 16, color: orange, width: pausedWidth)
        }
        canvas.fill(CGRect(x: 0, y: 76, width: rect.width, height: 1), PiPCanvas.rgb(0.2, 0.2, 0.22))

        let footerY = rect.height - 24
        var y: CGFloat = 84
        if snapshot.kind == 0 {
            if snapshot.tasks.isEmpty {
                canvas.text("Không có việc nào đang chạy.", x: 20, y: y, size: 19, color: dim, width: rect.width - 40)
                y += 30
            }
            for task in snapshot.tasks {
                let percent = task.fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
                canvas.text(task.title + percent, x: 20, y: y, size: 18, bold: true,
                            color: task.failed ? PiPCanvas.rgb(1, 0.35, 0.35) : white, width: rect.width - 40)
                y += 23
                canvas.text(task.detail, x: 20, y: y, size: 16, color: dim, width: rect.width - 40)
                y += 22
                if let fraction = task.fraction {
                    canvas.fill(CGRect(x: 20, y: y, width: rect.width - 40, height: 5), PiPCanvas.rgb(0.2, 0.2, 0.22))
                    canvas.fill(CGRect(x: 20, y: y, width: (rect.width - 40) * CGFloat(min(max(fraction, 0), 1)), height: 5), accent)
                    y += 11
                }
                y += 4
            }
            if !snapshot.lines.isEmpty {
                canvas.fill(CGRect(x: 0, y: y, width: rect.width, height: 1), PiPCanvas.rgb(0.15, 0.15, 0.17))
                y += 6
            }
        }
        // The terminal page uses a smaller font: more rows fit.
        let size: CGFloat = snapshot.kind == 1 ? 17 : 19
        let step: CGFloat = snapshot.kind == 1 ? 21.5 : 24.5
        for line in snapshot.lines {
            if y > footerY - step + 2 { break }
            canvas.text(line, x: 20, y: y, size: size, color: PiPCanvas.rgb(0.9, 0.9, 0.9), width: rect.width - 40)
            y += step
        }
        canvas.fill(CGRect(x: 0, y: footerY - 3, width: rect.width, height: 1), PiPCanvas.rgb(0.15, 0.15, 0.17))
        canvas.text("⏮ ⏭ đổi trang   ⏯ dừng / tiếp   ⤢ mở trang này trong app", x: 20, y: footerY + 2, size: 13,
                    color: faint, width: rect.width - 40)
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

// MARK: - Audio off the main thread

/// The PiP window's audio session and silent keep-alive loop. Apple's AVAudioSession notes say activation is a
/// synchronous call that can take a noticeable time (it waits for the media server) and should not run on the main
/// thread; AVAudioPlayer's `play()` activates the session too. Everything here runs on one serial queue, in order.
final class PiPAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "3012.pip.audio", qos: .userInitiated)
    /// Used on `queue` only.
    private var player: AVAudioPlayer?
    /// Called (on the audio queue) with a line for the log when a call fails. Set once, before first use.
    var onError: ((String) -> Void)?

    func configure(mixWithOthers: Bool) {
        queue.async { self.configureNow(mixWithOthers: mixWithOthers) }
    }

    /// `anyPlayback`: a session already in the playback category is left as it is (the terminal keep-alive must not
    /// reset PiP's movie mode, which can end an open window); otherwise PiP's playback / movie playback is set.
    func startKeepAlive(wav: Data, mixWithOthers: Bool, anyPlayback: Bool = false) {
        queue.async {
            guard self.player == nil else { return }
            if anyPlayback {
                let session = AVAudioSession.sharedInstance()
                do {
                    if session.category != .playback { try session.setCategory(.playback, options: [.mixWithOthers]) }
                    try session.setActive(true)
                } catch {
                    self.onError?("audio session: \(error.localizedDescription)")
                }
            } else {
                self.configureNow(mixWithOthers: mixWithOthers)
            }
            self.makePlayer(wav)
        }
    }

    func stopKeepAlive() {
        queue.async {
            self.player?.stop()
            self.player = nil
        }
    }

    func resumeKeepAlive(mixWithOthers: Bool) {
        queue.async {
            self.configureNow(mixWithOthers: mixWithOthers)
            self.player?.play()
        }
    }

    private func makePlayer(_ wav: Data) {
        do {
            let player = try AVAudioPlayer(data: wav)
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            self.player = player
        } catch {
            onError?("background keep-alive failed: \(error.localizedDescription)")
        }
    }

    private func configureNow(mixWithOthers: Bool) {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = mixWithOthers ? [.mixWithOthers] : []
        do {
            // Unchanged values are not set again: a category change while the window is open can end it.
            if session.category != .playback || session.mode != .moviePlayback || session.categoryOptions != options {
                try session.setCategory(.playback, mode: .moviePlayback, options: options)
            }
            try session.setActive(true)
        } catch {
            onError?("audio session: \(error.localizedDescription)")
        }
    }
}

// MARK: - AVKit delegates (kept out of the MainActor class, AVKit calls them on its own queues)

final class PiPProxy: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var onWillStart: (() -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onFail: ((String, Int, String) -> Void)?
    /// ⏭ (true) / ⏮ (false): next / previous page.
    var onSkip: ((Bool) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    var onRestore: ((@escaping (Bool) -> Void) -> Void)?
    private let lock = NSLock()
    private var _paused = false
    /// Read by AVKit on its own queue.
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onWillStart?()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStart?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStop?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        let ns = error as NSError
        onFail?(ns.domain, ns.code, ns.localizedDescription)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard let onRestore else { completionHandler(false); return }
        onRestore(completionHandler)
    }

    // AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        onPlaying?(playing)
        // The play / pause button reads the state again.
        DispatchQueue.main.async { pictureInPictureController.invalidatePlaybackState() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(value: 3600 * 24, timescale: 1))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        paused
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        onSkip?(skipInterval.seconds >= 0)
        completionHandler()
    }
}

// MARK: - Frame → CMSampleBuffer

/// Draws frames into pixel buffers taken from a pool (a 1.4 MB buffer used to be allocated for every frame) and wraps
/// them in sample buffers timestamped "now", the way UIPiPView does it. Used on the PiP render queue only.
final class PiPFrameFactory: @unchecked Sendable {
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero

    /// `draw` gets a top-left-origin canvas of `size` points.
    func makeSampleBuffer(size: CGSize, draw: (PiPCanvas) -> Void) -> CMSampleBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)
        guard let buffer = pixelBuffer(width: width, height: height, size: size) else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return nil }

        // Top-left origin, like the layout code expects.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        draw(PiPCanvas(context: context, bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height)))

        var format: CMFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format)
        guard formatStatus == 0, let format else { return nil }

        let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 60)
        let timing = CMSampleTimingInfo(
            duration: CMTime(seconds: 1, preferredTimescale: 60),
            presentationTimeStamp: now,
            decodeTimeStamp: now)
        return try? CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
    }

    private func pixelBuffer(width: Int, height: Int, size: CGSize) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferCGBitmapContextCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        if pool == nil || poolSize != size {
            var created: CVPixelBufferPool?
            let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary, &created)
            pool = created
            poolSize = size
        }
        var buffer: CVPixelBuffer?
        if let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer {
            return buffer
        }
        // No pool (or it is exhausted): a one-off buffer, as before.
        let created = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB,
                                          attributes as CFDictionary, &buffer)
        return created == kCVReturnSuccess ? buffer : nil
    }
}

/// A top-left-origin CoreGraphics context with one-line CoreText labels (truncated with "…"): thread-safe, unlike
/// UIKit's string drawing.
struct PiPCanvas {
    let context: CGContext
    let bounds: CGRect

    static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
        CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, 1]) ?? CGColor(gray: 1, alpha: 1)
    }

    func fill(_ rect: CGRect, _ color: CGColor) {
        context.setFillColor(color)
        context.fill(rect)
    }

    private static func font(_ size: CGFloat, bold: Bool) -> CTFont {
        UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular) as CTFont
    }

    private static func line(_ text: String, size: CGFloat, bold: Bool, color: CGColor) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size, bold: bold),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    func width(of text: String, size: CGFloat, bold: Bool = false) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(Self.line(text, size: size, bold: bold, color: Self.rgb(1, 1, 1)), nil, nil, nil))
    }

    /// One line whose top is at `y`, cut to `width` with an ellipsis.
    func text(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, bold: Bool = false, color: CGColor, width: CGFloat) {
        let clean = text.replacingOccurrences(of: "\t", with: "  ")
        var line = Self.line(clean, size: size, bold: bold, color: color)
        if CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) > width {
            let ellipsis = Self.line("…", size: size, bold: bold, color: color)
            line = CTLineCreateTruncatedLine(line, Double(max(width, 1)), .end, ellipsis) ?? line
        }
        var ascent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, nil, nil)
        context.saveGState()
        // The context is flipped for a top-left origin: flip the glyphs back.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: y + ascent)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
