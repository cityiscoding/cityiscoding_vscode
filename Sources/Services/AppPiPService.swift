import AVFoundation
import AVKit
import Combine
import CoreText
import UIKit

/// Floating Picture-in-Picture window (like YouTube's on iOS) that keeps the live Alpine terminal output on screen
/// while the user is in another app. iOS only allows PiP for video, so the window plays a "video" whose frames are
/// drawn here (terminal tail + JIT / process status) through `AVSampleBufferDisplayLayer` (iOS 15+).
///
/// EXPERIMENTAL and unverified on devices: starting PiP by itself when the app is left relies on
/// `canStartPictureInPictureAutomaticallyFromInline`, which iOS may refuse for non-AVPlayer sources. The manual
/// button always works while the app is in the foreground (a user gesture is mandatory for an explicit start) and
/// the window then survives leaving the app. The frame/sample-buffer recipe follows UIPiPView (uakihir0).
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

    private enum Keys {
        static let auto = "3012.pip.auto"
        static let requireJIT = "3012.pip.requireJIT"
        static let preferPiP = "3012.pip.preferPiP"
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

    private override init() {
        let defaults = UserDefaults.standard
        autoEnabled = (defaults.object(forKey: Keys.auto) as? Bool) ?? true
        requireJIT = (defaults.object(forKey: Keys.requireJIT) as? Bool) ?? true
        preferPiP = (defaults.object(forKey: Keys.preferPiP) as? Bool) ?? false
        super.init()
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
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.willResignActive() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didEnterBackground() }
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
        if isActive { controller?.stopPictureInPicture() }
        guard shouldAutoStart else { return }
        // Created a moment after launch: building the controller while the first screen is still loading can glitch.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.armIfNeeded()
        }
    }

    private func willResignActive() {
        guard controller != nil, shouldAutoStart || isActive else { return }
        renderFrame()
        startFrameTimer(interval: 1)
    }

    private func didEnterBackground() {
        if !isActive { stopFrameTimer() }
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
        guard shouldAutoStart, isSupported, UIApplication.shared.applicationState == .active else { return }
        guard ensureController() != nil else { return }
        // Armed only: one frame now and a slow keep-alive; frames are drawn only when something changed.
        renderFrame(force: true)
        startFrameTimer(interval: 5)
    }

    // MARK: - Manual control

    /// Start (or stop) PiP right now. Must come from a user action.
    public func toggleNow() {
        guard isSupported else {
            statusText = "Thiết bị/iOS này không hỗ trợ PiP."
            return
        }
        guard let controller = ensureController() else { return }
        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
            return
        }
        renderFrame(force: true)
        startFrameTimer(interval: 1)
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            statusText = "Đang mở PiP…"
        } else {
            statusText = "PiP chưa sẵn sàng — thử lại sau vài giây."
        }
    }

    // MARK: - Controller

    private func ensureController() -> AVPictureInPictureController? {
        if let controller { return controller }
        guard isSupported else { return nil }
        configureAudioSession()
        attachHostView()

        let proxy = PiPProxy()
        proxy.onStart = { [weak self] in Task { @MainActor in self?.pipDidStart() } }
        proxy.onStop = { [weak self] in Task { @MainActor in self?.pipDidStop() } }
        proxy.onFail = { [weak self] message in Task { @MainActor in self?.statusText = "PiP lỗi: " + message } }
        proxy.onSkip = { [weak self] forward in Task { @MainActor in self?.turnPage(forward: forward) } }
        proxy.onPlaying = { [weak self] playing in Task { @MainActor in self?.setPaused(!playing) } }
        self.proxy = proxy

        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: proxy)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = proxy
        // Skip buttons on: they switch the window's pages (progress / terminal / agent).
        pip.requiresLinearPlayback = false
        pip.canStartPictureInPictureAutomaticallyFromInline = shouldAutoStart
        controller = pip

        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in self?.isReady = possible }
        }
        renderFrame()
        return pip
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = preferPiP ? [] : [.mixWithOthers]
        try? session.setCategory(.playback, mode: .moviePlayback, options: options)
        try? session.setActive(true)
    }

    /// The layer must live in the window hierarchy or iOS never reports PiP as possible; it is practically invisible.
    private func attachHostView() {
        guard hostView.superview == nil else { return }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let window else { return }
        hostView.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        hostView.alpha = 0.01
        hostView.isUserInteractionEnabled = false
        displayLayer.frame = hostView.bounds
        displayLayer.videoGravity = .resizeAspect
        hostView.layer.addSublayer(displayLayer)
        window.insertSubview(hostView, at: 0)
    }

    private func pipDidStart() {
        isActive = true
        statusText = "PiP đang chạy."
        startFrameTimer(interval: 1)
    }

    private func pipDidStop() {
        isActive = false
        statusText = ""
        paused = false
        proxy?.paused = false
        if UIApplication.shared.applicationState == .active, shouldAutoStart {
            startFrameTimer(interval: 5)
        } else {
            stopFrameTimer()
        }
    }

    // MARK: - Frames

    /// What one frame shows. Frames are drawn only when this changes (plus a keep-alive), and off the main thread:
    /// a new bitmap with the whole terminal re-read twice a second on the main thread is what made the app slow
    /// while PiP was armed or open.
    struct Snapshot: Equatable {
        var header = ""
        var jitOn = false
        var page = 0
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

    /// Pages switched with the PiP window's skip buttons: what is running, the terminal, the agent.
    nonisolated private static let pageTitles = ["Tiến trình", "Terminal", "Agent"]
    private var page = 0
    private var paused = false
    private var lastSnapshot: Snapshot?
    private var lastEnqueue = Date.distantPast
    private var transcriptCache: (session: UUID?, revision: Int, lines: [String]) = (nil, -1, [])
    private let renderQueue = DispatchQueue(label: "3012.pip.render", qos: .userInitiated)
    private var rendering = false

    private func startFrameTimer(interval: TimeInterval) {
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
        let count = Self.pageTitles.count
        page = (page + (forward ? 1 : count - 1)) % count
        renderFrame(force: true)
    }

    /// Pause freezes the window on the current frame; play resumes live updates.
    fileprivate func setPaused(_ value: Bool) {
        paused = value
        renderFrame(force: true)
    }

    private func renderFrame(force: Bool = false) {
        let snapshot = makeSnapshot()
        // Unchanged: nothing to draw, except a frame every few seconds so iOS keeps the "video" alive.
        if !force, snapshot == lastSnapshot, Date().timeIntervalSince(lastEnqueue) < 5 { return }
        if paused, !force, lastSnapshot != nil { return }
        // Never queue frames behind a slow one.
        guard !rendering || force else { return }
        lastSnapshot = snapshot
        lastEnqueue = Date()
        rendering = true
        let layer = displayLayer
        let size = frameSize
        renderQueue.async { [weak self] in
            if layer.status == .failed { layer.flush() }
            if let buffer = PiPFrameFactory.makeSampleBuffer(size: size, draw: { canvas in Self.drawHUD(snapshot, on: canvas) }) {
                layer.enqueue(buffer)
            }
            Task { @MainActor in self?.rendering = false }
        }
    }

    private func makeSnapshot() -> Snapshot {
        var snapshot = Snapshot()
        snapshot.jitOn = JITStatusService.shared.isEnabled
        snapshot.page = page
        snapshot.paused = paused
        let processes = AlpineRuntimeService.shared.activeProcessCount
        // Minutes only: a seconds clock made every frame different.
        snapshot.header = (snapshot.jitOn ? "JIT ON" : "JIT OFF") + "   " + String(processes) + " proc   " + Self.clockFormatter.string(from: Date())
        snapshot.tasks = currentTasks()
        switch page {
        case 1:
            snapshot.lines = terminalLines(limit: 15)
        case 2:
            snapshot.lines = agentLines(limit: 15)
        default:
            // The overview: every task with its progress, then the last lines of the terminal underneath.
            snapshot.lines = terminalLines(limit: max(0, 12 - snapshot.tasks.count * 2))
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

    /// The selected terminal's last lines, re-read only when that terminal printed something.
    private func terminalLines(limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        let manager = AlpineTerminalManager.shared
        guard let session = manager.sessions.first(where: { $0.id == manager.selectedID }) ?? manager.sessions.last else {
            return ["Chưa mở terminal.", "Mở tab Terminal để xem output tại đây."]
        }
        if transcriptCache.session != session.id || transcriptCache.revision != session.outputRevision {
            let lines = session.transcriptTail(maxLines: 16, maxChars: 4000).components(separatedBy: "\n")
            transcriptCache = (session: Optional(session.id), revision: session.outputRevision, lines: Array(lines.suffix(16)))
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

    /// The frame: header, page tabs, task rows with progress bars, then text lines. Runs on the render queue, so it
    /// draws with CoreGraphics / CoreText only.
    nonisolated private static func drawHUD(_ snapshot: Snapshot, on canvas: PiPCanvas) {
        let rect = canvas.bounds
        canvas.fill(rect, PiPCanvas.rgb(0.055, 0.063, 0.09))
        let white = PiPCanvas.rgb(1, 1, 1)
        let dim = PiPCanvas.rgb(0.75, 0.75, 0.75)
        let accent = PiPCanvas.rgb(0.25, 0.6, 1)
        let orange = PiPCanvas.rgb(1, 0.6, 0.1)

        canvas.text(AppBrand.name, x: 20, y: 12, size: 24, bold: true, color: white, width: 300)
        let badgeColor = snapshot.jitOn ? PiPCanvas.rgb(0.3, 0.85, 0.5) : orange
        let badgeWidth = canvas.width(of: snapshot.header, size: 18, bold: true)
        canvas.text(snapshot.header, x: rect.width - badgeWidth - 20, y: 15, size: 18, bold: true, color: badgeColor, width: badgeWidth + 4)

        // Page tabs (⏮ / ⏭ switch them).
        var x: CGFloat = 20
        for (index, title) in pageTitles.enumerated() {
            let selected = index == snapshot.page
            let label = (selected ? "● " : "○ ") + title
            canvas.text(label, x: x, y: 50, size: 16, color: selected ? white : PiPCanvas.rgb(0.55, 0.55, 0.55), width: 200)
            x += canvas.width(of: label, size: 16) + 22
        }
        if snapshot.paused {
            canvas.text("⏸ đã tạm dừng cập nhật", x: x, y: 50, size: 16, color: orange, width: rect.width - x - 20)
        }
        canvas.fill(CGRect(x: 0, y: 76, width: rect.width, height: 1), PiPCanvas.rgb(0.2, 0.2, 0.22))

        var y: CGFloat = 84
        if snapshot.page == 0 {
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
        for line in snapshot.lines {
            if y > rect.height - 24 { break }
            canvas.text(line, x: 20, y: y, size: 19, color: PiPCanvas.rgb(0.9, 0.9, 0.9), width: rect.width - 40)
            y += 24.5
        }
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

// MARK: - AVKit delegates (kept out of the MainActor class, AVKit calls them on its own queues)

final class PiPProxy: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onFail: ((String) -> Void)?
    /// ⏭ (true) / ⏮ (false): next / previous page.
    var onSkip: ((Bool) -> Void)?
    var onPlaying: ((Bool) -> Void)?
    private let lock = NSLock()
    private var _paused = false
    /// Read by AVKit on its own queue.
    var paused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStart?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStop?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        onFail?(error.localizedDescription)
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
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

enum PiPFrameFactory {
    /// Draws one frame (`draw` gets a top-left-origin canvas of `size` points) and wraps it in a sample buffer
    /// timestamped "now", the way UIPiPView does it. Safe on any thread.
    static func makeSampleBuffer(size: CGSize, draw: (PiPCanvas) -> Void) -> CMSampleBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferCGBitmapContextCompatibilityKey: kCFBooleanTrue as Any,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let created = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB,
                                          attributes as CFDictionary, &pixelBuffer)
        guard created == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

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
