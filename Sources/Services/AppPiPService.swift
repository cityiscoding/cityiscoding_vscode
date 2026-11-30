import AVFoundation
import AVKit
import Combine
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
        startFrameTimer(interval: 0.5)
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
        startFrameTimer(interval: 1)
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
        renderFrame()
        startFrameTimer(interval: 0.5)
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
        self.proxy = proxy

        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: proxy)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = proxy
        pip.requiresLinearPlayback = true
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
        startFrameTimer(interval: 0.5)
    }

    private func pipDidStop() {
        isActive = false
        statusText = ""
        if UIApplication.shared.applicationState == .active {
            startFrameTimer(interval: 1)
        } else {
            stopFrameTimer()
        }
    }

    // MARK: - Frames

    private func startFrameTimer(interval: TimeInterval) {
        frameTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderFrame() }
        }
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func renderFrame() {
        if displayLayer.status == .failed { displayLayer.flush() }
        let size = frameSize
        guard let buffer = PiPFrameFactory.makeSampleBuffer(size: size, draw: { rect in self.drawHUD(in: rect) }) else { return }
        displayLayer.enqueue(buffer)
    }

    /// Terminal tail + status, drawn with UIKit text into the bitmap context of the frame.
    private func drawHUD(in rect: CGRect) {
        let background = UIColor(red: 0.055, green: 0.063, blue: 0.09, alpha: 1)
        background.setFill()
        UIRectFill(rect)

        let jitOn = JITStatusService.shared.isEnabled
        let processes = AlpineRuntimeService.shared.activeProcessCount
        let clock = Self.clockFormatter.string(from: Date())

        let titleFont = UIFont.monospacedSystemFont(ofSize: 24, weight: .bold)
        let badgeFont = UIFont.monospacedSystemFont(ofSize: 18, weight: .semibold)
        let bodyFont = UIFont.monospacedSystemFont(ofSize: 19, weight: .regular)

        (AppBrand.name as NSString).draw(at: CGPoint(x: 20, y: 12), withAttributes: [.font: titleFont, .foregroundColor: UIColor.white])
        let badges = (jitOn ? "JIT ON" : "JIT OFF") + "   " + String(processes) + " proc   " + clock
        let badgeAttributes: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: jitOn ? UIColor(red: 0.3, green: 0.85, blue: 0.5, alpha: 1) : UIColor.orange
        ]
        let badgeWidth = (badges as NSString).size(withAttributes: badgeAttributes).width
        (badges as NSString).draw(at: CGPoint(x: rect.width - badgeWidth - 20, y: 15), withAttributes: badgeAttributes)

        UIColor(white: 1, alpha: 0.12).setFill()
        UIRectFill(CGRect(x: 0, y: 50, width: rect.width, height: 1))

        let manager = AlpineTerminalManager.shared
        let session = manager.sessions.first(where: { $0.id == manager.selectedID }) ?? manager.sessions.last
        var lines: [String]
        if let session {
            lines = session.transcriptTail(maxLines: 16, maxChars: 4000).components(separatedBy: "\n")
        } else {
            lines = ["Chưa mở terminal Alpine.", "Mở terminal để xem output tại đây."]
        }
        if lines.count > 16 { lines = Array(lines.suffix(16)) }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: UIColor(white: 0.9, alpha: 1),
            .paragraphStyle: paragraph
        ]
        var y: CGFloat = 62
        for line in lines {
            (line as NSString).draw(in: CGRect(x: 20, y: y, width: rect.width - 40, height: 24), withAttributes: attributes)
            y += 24.5
            if y > rect.height - 20 { break }
        }
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

// MARK: - AVKit delegates (kept out of the MainActor class, AVKit calls them on its own queues)

final class PiPProxy: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onFail: ((String) -> Void)?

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

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(value: 3600 * 24, timescale: 1))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

// MARK: - Frame → CMSampleBuffer

enum PiPFrameFactory {
    /// Draws one frame with UIKit (`draw` gets a top-left-origin rect of `size` points) and wraps it in a sample
    /// buffer timestamped "now", the way UIPiPView does it.
    static func makeSampleBuffer(size: CGSize, draw: (CGRect) -> Void) -> CMSampleBuffer? {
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

        // UIKit text drawing expects a top-left origin.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        draw(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        UIGraphicsPopContext()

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
