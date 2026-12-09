import SwiftUI
import UIKit

// Coalesce on the reader thread before scheduling work on the main actor.
private final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !pending else { return false }
        pending = true
        return true
    }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        pending = false
    }
}

// MARK: - Session

/// The VNC connection to the running desktop VM, plus the pointer / modifier state shared by the screen and toolbar.
@MainActor
final class VMDisplaySession: ObservableObject {
    static let shared = VMDisplaySession()

    enum PointerMode: String { case direct, trackpad }

    @Published private(set) var status = ""
    @Published var pointerMode: PointerMode = PointerMode(rawValue: UserDefaults.standard.string(forKey: "3012.vm.pointer") ?? "") ?? .direct {
        didSet { UserDefaults.standard.set(pointerMode.rawValue, forKey: "3012.vm.pointer") }
    }
    @Published var keyboardVisible = false
    /// Sticky modifiers (Ctrl, Alt, Super, Shift) held until the next key.
    @Published private(set) var heldModifiers: Set<UInt32> = []

    private(set) var client: RFBClient?
    private var connectedFor: UUID?
    /// Set by the screen view; called on the main thread when the framebuffer changed.
    var onFrame: (() -> Void)?
    private var frameGate: FrameGate?

    func connect(to vm: VirtualMachineConfig) {
        if connectedFor == vm.id, client != nil { return }
        disconnect()
        let client = RFBClient()
        self.client = client
        connectedFor = vm.id
        status = "Đang kết nối màn hình…"
        let gate = FrameGate()
        frameGate = gate
        let token = ObjectIdentifier(client)
        client.onUpdate = { [weak self] in
            guard gate.claim() else { return }
            Task { @MainActor [weak self] in self?.frameArrived(token, gate) }
        }
        client.onDisconnect = { [weak self] message in
            Task { @MainActor [weak self] in self?.connectionEnded(token, message) }
        }
        client.connect(unixPath: VirtualMachineService.shared.socketPath(kind: "v"), attempts: 300)
    }

    private func frameArrived(_ token: ObjectIdentifier, _ gate: FrameGate) {
        guard let client, ObjectIdentifier(client) == token, frameGate === gate else {
            gate.reset()
            return
        }
        if !status.isEmpty { status = "" }
        guard let onFrame else { gate.reset(); return }
        onFrame()
    }

    private func connectionEnded(_ token: ObjectIdentifier, _ message: String) {
        guard let current = client, ObjectIdentifier(current) == token else { return }
        AppDiagnosticLog.shared.record("display", message, level: "error")
        client = nil
        connectedFor = nil
        frameGate?.reset()
        frameGate = nil
        status = message
        onFrame?()
    }

    func frameConsumed() { frameGate?.reset() }

    func disconnect() {
        client?.close()
        client = nil
        connectedFor = nil
        frameGate?.reset()
        frameGate = nil
        heldModifiers = []
        onFrame?()
    }

    func toggleModifier(_ key: UInt32) {
        if heldModifiers.contains(key) {
            heldModifiers.remove(key)
            client?.sendKey(key, down: false)
        } else {
            heldModifiers.insert(key)
            client?.sendKey(key, down: true)
        }
    }

    private func releaseModifiers() {
        for key in heldModifiers { client?.sendKey(key, down: false) }
        heldModifiers = []
    }

    /// A key press with the sticky modifiers, which are released afterwards.
    func press(_ keysym: UInt32, modifiers: [UInt32] = []) {
        client?.tap(keysym, modifiers: modifiers)
        releaseModifiers()
    }

    func type(_ text: String) {
        guard let client else { return }
        if heldModifiers.isEmpty {
            client.type(text)
        } else {
            // A shortcut such as Ctrl + c: send the plain key, the held modifiers apply to it.
            for scalar in text.lowercased().unicodeScalars { client.tap(RFBKeys.keysym(for: scalar)) }
            releaseModifiers()
        }
    }
}

// MARK: - Screen view

/// Draws the guest screen (aspect fit, pinch to zoom) and turns touches and hardware keys into guest input.
final class VMScreenUIView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    private let session: VMDisplaySession
    private let screenLayer = CALayer()
    private let cursorLayer = CAShapeLayer()
    private var guestSize = CGSize.zero
    private var zoom: CGFloat = 1
    private var zoomAtStart: CGFloat = 1
    /// Guest pixel position of the pointer.
    private var cursor = CGPoint(x: 0, y: 0)
    private var dragging = false
    private var lastPan = CGPoint.zero
    private var scrollRemainder: CGFloat = 0
    /// Direct mode, zoomed in: the guest point kept in the middle of the view (moved by two fingers). A tap no
    /// longer re-centres the zoomed view on the touched point, which made the picture jump on every click.
    private var viewFocus: CGPoint?
    /// Direct mode long press: where it started; moving from there turns it into a drag, lifting in place into a
    /// right click (like a long press on iOS).
    private var holdStart: CGPoint?
    /// The last tap, so a double tap lands on the same guest pixel (X11 / Windows reject a double click that moved).
    private var lastTap: (time: Date, view: CGPoint, guest: CGPoint)?

    init(session: VMDisplaySession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        screenLayer.magnificationFilter = .linear
        screenLayer.minificationFilter = .trilinear
        screenLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer.addSublayer(screenLayer)
        let arrow = UIBezierPath()
        arrow.move(to: .zero)
        arrow.addLine(to: CGPoint(x: 0, y: 17))
        arrow.addLine(to: CGPoint(x: 4.5, y: 13))
        arrow.addLine(to: CGPoint(x: 8, y: 20))
        arrow.addLine(to: CGPoint(x: 11, y: 18.5))
        arrow.addLine(to: CGPoint(x: 7.5, y: 12))
        arrow.addLine(to: CGPoint(x: 12.5, y: 12))
        arrow.close()
        cursorLayer.path = arrow.cgPath
        cursorLayer.fillColor = UIColor.white.cgColor
        cursorLayer.strokeColor = UIColor.black.cgColor
        cursorLayer.lineWidth = 1
        cursorLayer.actions = ["position": NSNull(), "hidden": NSNull()]
        cursorLayer.isHidden = true
        layer.addSublayer(cursorLayer)
        installGestures()
        session.onFrame = { [weak self] in self?.setNeedsFrame() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Drawing

    private var frameScheduled = false

    private func setNeedsFrame() {
        guard !frameScheduled else { return }
        frameScheduled = true
        // At most ~30 frames a second: QEMU can report many small updates.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) { [weak self] in self?.drawFrame() }
    }

    private func drawFrame() {
        frameScheduled = false
        session.frameConsumed()
        guard let client = session.client else {
            screenLayer.contents = nil
            guestSize = .zero
            cursorLayer.isHidden = true
            return
        }
        let shot = client.snapshot()
        guard shot.width > 0, shot.height > 0, shot.data.count >= shot.width * shot.height * 4,
              let provider = CGDataProvider(data: shot.data as CFData),
              let image = CGImage(width: shot.width, height: shot.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: shot.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        let size = CGSize(width: shot.width, height: shot.height)
        if size != guestSize {
            guestSize = size
            cursor = CGPoint(x: size.width / 2, y: size.height / 2)
            setNeedsLayout()
        }
        screenLayer.contents = image
    }

    var screenshot: UIImage? {
        guard let contents = screenLayer.contents else { return nil }
        return UIImage(cgImage: contents as! CGImage)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutScreen()
    }

    private func layoutScreen() {
        guard guestSize.width > 0, guestSize.height > 0 else { return }
        let fit = min(bounds.width / guestSize.width, bounds.height / guestSize.height)
        let scale = fit * zoom
        let size = CGSize(width: guestSize.width * scale, height: guestSize.height * scale)
        var origin = CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
        // When zoomed, keep the pointer (trackpad) or the chosen area (direct touch) in view.
        let focus = session.pointerMode == .direct ? (viewFocus ?? cursor) : cursor
        if size.width > bounds.width {
            origin.x = min(0, max(bounds.width - size.width, bounds.width / 2 - focus.x * scale))
        }
        if size.height > bounds.height {
            origin.y = min(0, max(bounds.height - size.height, bounds.height / 2 - focus.y * scale))
        }
        screenLayer.frame = CGRect(origin: origin, size: size)
        // A finger is the pointer in direct mode, as on a phone; the arrow is for trackpad mode.
        cursorLayer.isHidden = session.pointerMode == .direct
        cursorLayer.position = CGPoint(x: origin.x + cursor.x * scale, y: origin.y + cursor.y * scale)
    }

    private func guestPoint(_ viewPoint: CGPoint) -> CGPoint {
        let frame = screenLayer.frame
        guard frame.width > 0, frame.height > 0 else { return .zero }
        let x = (viewPoint.x - frame.minX) / frame.width * guestSize.width
        let y = (viewPoint.y - frame.minY) / frame.height * guestSize.height
        return CGPoint(x: max(0, min(x, guestSize.width - 1)), y: max(0, min(y, guestSize.height - 1)))
    }

    // MARK: Pointer

    private func send(buttons: UInt8) {
        session.client?.sendPointer(x: Int(cursor.x), y: Int(cursor.y), buttons: buttons)
        layoutScreen()
    }

    private func click(_ mask: UInt8) {
        send(buttons: mask)
        send(buttons: 0)
    }

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        rightTap.numberOfTouchesRequired = 2
        let middleTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap(_:)))
        middleTap.numberOfTouchesRequired = 3
        let long = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        long.minimumPressDuration = 0.45
        let drag = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        drag.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        for gesture in [tap, rightTap, middleTap, long, drag, scroll, pinch] as [UIGestureRecognizer] {
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIPinchGestureRecognizer || other is UIPinchGestureRecognizer
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if session.pointerMode == .direct {
            let point = gesture.location(in: self)
            if let last = lastTap, Date().timeIntervalSince(last.time) < 0.45, hypot(point.x - last.view.x, point.y - last.view.y) < 24 {
                cursor = last.guest
            } else {
                cursor = guestPoint(point)
            }
            lastTap = (Date(), point, cursor)
        }
        click(1)
        if !isFirstResponder { becomeFirstResponder() }
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        if session.pointerMode == .direct { cursor = guestPoint(gesture.location(in: self)) }
        click(4)
    }

    @objc private func handleThreeFingerTap(_ gesture: UITapGestureRecognizer) {
        click(2)
    }

    /// Direct mode: right click. Trackpad mode: hold to start a drag with the left button.
    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            if session.pointerMode == .direct {
                holdStart = gesture.location(in: self)
                cursor = guestPoint(gesture.location(in: self))
                send(buttons: 0)
            } else {
                dragging = true
                lastPan = gesture.location(in: self)
                send(buttons: 1)
            }
        case .changed where session.pointerMode == .direct:
            let point = gesture.location(in: self)
            if !dragging, let start = holdStart, hypot(point.x - start.x, point.y - start.y) > 10 {
                // Hold, then move: press at the start point and drag (windows, selections, icons).
                dragging = true
                send(buttons: 1)
            }
            if dragging {
                cursor = guestPoint(point)
                send(buttons: 1)
            }
        case .changed where dragging:
            let point = gesture.location(in: self)
            moveCursor(by: CGPoint(x: point.x - lastPan.x, y: point.y - lastPan.y))
            lastPan = point
            send(buttons: 1)
        case .ended, .cancelled:
            if dragging {
                dragging = false
                send(buttons: 0)
            } else if session.pointerMode == .direct, holdStart != nil, gesture.state == .ended {
                // Held in place: right click (context menu).
                click(4)
            }
            holdStart = nil
        default:
            break
        }
    }

    private func moveCursor(by delta: CGPoint) {
        let frame = screenLayer.frame
        guard frame.width > 0 else { return }
        let scale = guestSize.width / frame.width
        let speed = max(1, min(2.5, hypot(delta.x, delta.y) / 6))
        cursor.x = max(0, min(guestSize.width - 1, cursor.x + delta.x * scale * speed))
        cursor.y = max(0, min(guestSize.height - 1, cursor.y + delta.y * scale * speed))
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        if session.pointerMode == .direct {
            // A one-finger swipe scrolls, as on a phone; it used to press the left button and select or drag
            // instead. Dragging is hold-then-move (long press).
            if gesture.state == .began {
                let start = CGPoint(x: point.x - gesture.translation(in: self).x, y: point.y - gesture.translation(in: self).y)
                cursor = guestPoint(start)
                send(buttons: 0)
            }
            scroll(gesture)
            return
        }
        switch gesture.state {
        case .began:
            lastPan = point
        case .changed:
            moveCursor(by: CGPoint(x: point.x - lastPan.x, y: point.y - lastPan.y))
            lastPan = point
            send(buttons: dragging ? 1 : 0)
        default:
            break
        }
    }

    @objc private func handleScroll(_ gesture: UIPanGestureRecognizer) {
        if session.pointerMode == .direct, zoom > 1, screenLayer.frame.width > 0 {
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let scale = guestSize.width / screenLayer.frame.width
            var focus = viewFocus ?? cursor
            focus.x = max(0, min(guestSize.width, focus.x - delta.x * scale))
            focus.y = max(0, min(guestSize.height, focus.y - delta.y * scale))
            viewFocus = focus
            layoutScreen()
            return
        }
        scroll(gesture)
    }

    /// Wheel clicks from a pan: one per 20 points, the content follows the finger.
    private func scroll(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { scrollRemainder = 0 }
        scrollRemainder += gesture.translation(in: self).y
        gesture.setTranslation(.zero, in: self)
        while abs(scrollRemainder) >= 20 {
            click(scrollRemainder > 0 ? 8 : 16)
            scrollRemainder += scrollRemainder > 0 ? -20 : 20
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began {
            zoomAtStart = zoom
            if session.pointerMode == .direct, viewFocus == nil || zoom <= 1 { viewFocus = guestPoint(gesture.location(in: self)) }
        }
        zoom = max(1, min(5, zoomAtStart * gesture.scale))
        layoutScreen()
    }

    func resetZoom() {
        zoom = 1
        viewFocus = nil
        layoutScreen()
    }

    func zoomBy(_ factor: CGFloat) {
        zoom = max(1, min(5, zoom * factor))
        layoutScreen()
    }

    // MARK: On-screen mouse buttons

    /// 1 left, 2 middle, 4 right, 8 wheel up, 16 wheel down: at the pointer's position.
    func pressButton(_ mask: UInt8, times: Int = 1) {
        for _ in 0..<times {
            send(buttons: mask)
            send(buttons: dragging ? 1 : 0)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Keeps the left button down (drag windows, select text) until switched off.
    func setDragLock(_ on: Bool) {
        dragging = on
        send(buttons: on ? 1 : 0)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    private let emptyInput = UIView(frame: .zero)
    var showsSoftKeyboard = false {
        didSet {
            guard showsSoftKeyboard != oldValue else { return }
            reloadInputViews()
            if showsSoftKeyboard { becomeFirstResponder() }
        }
    }

    override var inputView: UIView? { showsSoftKeyboard ? nil : emptyInput }

    var hasText: Bool { true }
    func insertText(_ text: String) { session.type(text) }
    func deleteBackward() { session.press(RFBKeys.backspace) }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var keyboardType: UIKeyboardType { get { .asciiCapable } set {} }

    private static func keysym(for key: UIKey) -> UInt32? {
        switch key.keyCode {
        case .keyboardEscape: return RFBKeys.escape
        case .keyboardReturnOrEnter, .keypadEnter: return RFBKeys.enter
        case .keyboardDeleteOrBackspace: return RFBKeys.backspace
        case .keyboardDeleteForward: return RFBKeys.delete
        case .keyboardTab: return RFBKeys.tab
        case .keyboardLeftArrow: return RFBKeys.left
        case .keyboardRightArrow: return RFBKeys.right
        case .keyboardUpArrow: return RFBKeys.up
        case .keyboardDownArrow: return RFBKeys.down
        case .keyboardHome: return RFBKeys.home
        case .keyboardEnd: return RFBKeys.end
        case .keyboardPageUp: return RFBKeys.pageUp
        case .keyboardPageDown: return RFBKeys.pageDown
        case .keyboardLeftShift, .keyboardRightShift: return RFBKeys.shift
        case .keyboardLeftControl, .keyboardRightControl: return RFBKeys.control
        case .keyboardLeftAlt, .keyboardRightAlt: return RFBKeys.alt
        case .keyboardLeftGUI, .keyboardRightGUI: return RFBKeys.meta
        case .keyboardCapsLock: return RFBKeys.capsLock
        case .keyboardF1: return RFBKeys.function(1)
        case .keyboardF2: return RFBKeys.function(2)
        case .keyboardF3: return RFBKeys.function(3)
        case .keyboardF4: return RFBKeys.function(4)
        case .keyboardF5: return RFBKeys.function(5)
        case .keyboardF6: return RFBKeys.function(6)
        case .keyboardF7: return RFBKeys.function(7)
        case .keyboardF8: return RFBKeys.function(8)
        case .keyboardF9: return RFBKeys.function(9)
        case .keyboardF10: return RFBKeys.function(10)
        case .keyboardF11: return RFBKeys.function(11)
        case .keyboardF12: return RFBKeys.function(12)
        default:
            return key.charactersIgnoringModifiers.unicodeScalars.first.map { RFBKeys.keysym(for: $0) }
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key, let sym = Self.keysym(for: key) else { continue }
            session.client?.sendKey(sym, down: true)
            handled = true
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key, let sym = Self.keysym(for: key) else { continue }
            session.client?.sendKey(sym, down: false)
            handled = true
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}

/// Holds the screen view so the toolbar can ask it for a screenshot or reset the zoom.
final class VMScreenHandle {
    weak var view: VMScreenUIView?
}

struct VMScreenRepresentable: UIViewRepresentable {
    @ObservedObject var session: VMDisplaySession
    let handle: VMScreenHandle

    func makeUIView(context: Context) -> VMScreenUIView {
        let view = VMScreenUIView(session: session)
        handle.view = view
        return view
    }

    func updateUIView(_ view: VMScreenUIView, context: Context) {
        view.showsSoftKeyboard = session.keyboardVisible
    }
}

// MARK: - Full screen

/// Full-screen display of a desktop VM with the shortcut bar. Closing it leaves the VM running.
struct VMDisplayScreen: View {
    let machine: VirtualMachineConfig
    @ObservedObject var preferences: EditorPreferences
    var onClose: () -> Void

    @ObservedObject private var vms = VirtualMachineService.shared
    @ObservedObject private var setup = VMGuestSetup.shared
    @ObservedObject private var session = VMDisplaySession.shared
    @State private var showBars = true
    @State private var note = ""
    @State private var handle = VMScreenHandle()
    @AppStorage("3012.vm.mouseBar") private var showMouseBar = true
    @AppStorage("3012.vm.gestureHelpSeen") private var helpSeen = false
    @State private var showHelp = false
    @State private var dragLocked = false
    /// Landscape on a phone: the controls move to a narrow rail at the side, so the screen keeps the full height.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var landscape: Bool { verticalSizeClass == .compact }

    private var current: VirtualMachineConfig { vms.machines.first { $0.id == machine.id } ?? machine }
    private var running: Bool { vms.runningID == machine.id }

    var body: some View {
        Group {
            if landscape {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        screenArea
                        if showBars && session.keyboardVisible { keyBar }
                    }
                    if showBars { sideRail }
                }
            } else {
                // While typing, the guest screen gets the room: the top bar and the mouse buttons step aside (the
                // key bar keeps a hide-keyboard key), as the IDE's terminal does with the keyboard up.
                VStack(spacing: 0) {
                    if showBars && !session.keyboardVisible { topBar }
                    screenArea
                    if showBars && showMouseBar && running && !session.keyboardVisible {
                        mouseBar.frame(maxWidth: .infinity).background(Color(white: 0.08))
                    }
                    if showBars { keyBar }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if running { session.connect(to: current) }
            if !helpSeen { showHelp = true }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            session.keyboardVisible = false
            session.disconnect()
        }
        .onChange(of: vms.runState) { state in
            if state == .running, running { session.connect(to: current) }
            if !state.isActive { session.disconnect() }
        }
        // The keyboard can leave without our button (a hardware keyboard, the app going to the background): the flag
        // must follow, or the top bar stays hidden with no keyboard on screen.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { note in
            guard session.keyboardVisible,
                  let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            if end.height < 1 || end.minY >= UIScreen.main.bounds.height - 1 { session.keyboardVisible = false }
        }
    }

    /// The guest screen with its overlays (status, help, install progress, the button that brings the bars back).
    private var screenArea: some View {
            ZStack {
                VMScreenRepresentable(session: session, handle: handle)
                if !running {
                    stoppedOverlay
                } else if !session.status.isEmpty {
                    Text(session.status)
                        .font(.system(size: 13)).foregroundColor(.white)
                        .padding(10).background(Color.black.opacity(0.7)).cornerRadius(8)
                }
                if showHelp {
                    gestureHelp
                }
                if setup.desktopInstallID == machine.id || (setup.desktopFailed && !current.installed) {
                    installProgress
                }
                if !showBars {
                    VStack {
                        HStack {
                            Spacer()
                            Button { showBars = true } label: {
                                Image(systemName: "chevron.down.circle.fill").font(.system(size: 22))
                            }
                            .padding(8)
                        }
                        Spacer()
                    }
                }
            }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Button(action: onClose) { Image(systemName: "chevron.backward") }
            VStack(alignment: .leading, spacing: 0) {
                Text(current.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(verbatim: note.isEmpty ? "\(current.desktopOS.title) · \(current.memoryMB) MB · \(current.cpuCount) CPU" : note)
                    .font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            keyboardButton
            pointerModeButton
            shortcutMenu
            powerMenu
            moreMenu
        }
        .font(.system(size: 16))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    private var keyboardButton: some View {
        Button { session.keyboardVisible.toggle() } label: {
            Image(systemName: session.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
        }
    }

    private var pointerModeButton: some View {
        Button {
            session.pointerMode = session.pointerMode == .direct ? .trackpad : .direct
            handle.view?.setNeedsLayout()
            note = session.pointerMode == .direct
                ? preferences.tr("Cảm ứng: chạm = nhấp, vuốt = cuộn, giữ = chuột phải, giữ rồi kéo = kéo thả",
                                 "Touch: tap = click, swipe = scroll, hold = right click, hold then move = drag")
                : preferences.tr("Trackpad: kéo = di chuột, giữ rồi kéo = kéo thả", "Trackpad: pan = move, hold then pan = drag")
        } label: {
            Image(systemName: session.pointerMode == .direct ? "hand.tap" : "rectangle.and.hand.point.up.left")
        }
    }

    /// The less used controls, in one menu so the bar fits a phone in portrait.
    private var moreMenu: some View {
        Menu {
            Button {
                showMouseBar.toggle()
            } label: {
                Label(showMouseBar ? preferences.tr("Ẩn nút chuột", "Hide mouse buttons") : preferences.tr("Hiện nút chuột", "Show mouse buttons"),
                      systemImage: "computermouse")
            }
            Button { handle.view?.resetZoom() } label: {
                Label(preferences.tr("Vừa khít màn hình", "Fit to screen"), systemImage: "arrow.down.right.and.arrow.up.left")
            }
            Button { showBars = false } label: {
                Label(preferences.tr("Toàn màn hình", "Full screen"), systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button { showHelp = true } label: {
                Label(preferences.tr("Cách điều khiển", "Touch controls"), systemImage: "questionmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    /// Landscape: every control in one column at the trailing edge (mouse buttons included).
    private var sideRail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 14) {
                Button(action: onClose) { Image(systemName: "chevron.backward") }
                keyboardButton
                pointerModeButton
                shortcutMenu
                powerMenu
                moreMenu
                if showMouseBar && running {
                    Divider().frame(width: 28)
                    mouseKey("cursorarrow.click", nil) { handle.view?.pressButton(1) }
                    mouseKey("contextualmenu.and.cursorarrow", nil) { handle.view?.pressButton(4) }
                    mouseKey(dragLocked ? "lock.fill" : "hand.draw", nil, active: dragLocked) {
                        dragLocked.toggle()
                        handle.view?.setDragLock(dragLocked)
                    }
                    mouseKey("plus.magnifyingglass", nil) { handle.view?.zoomBy(1.35) }
                    mouseKey("minus.magnifyingglass", nil) { handle.view?.zoomBy(1 / 1.35) }
                }
            }
            .font(.system(size: 17))
            .padding(.vertical, 10)
        }
        .frame(width: 52)
        .background(Color(white: 0.08))
    }

    private var mouseBar: some View {
        HStack(spacing: 6) {
            mouseKey("cursorarrow.click", preferences.tr("Trái", "Left")) { handle.view?.pressButton(1) }
            mouseKey("cursorarrow.click.2", preferences.tr("Đúp", "Double")) { handle.view?.pressButton(1, times: 2) }
            mouseKey("contextualmenu.and.cursorarrow", preferences.tr("Phải", "Right")) { handle.view?.pressButton(4) }
            mouseKey(dragLocked ? "lock.fill" : "hand.draw", preferences.tr("Kéo", "Drag"), active: dragLocked) {
                dragLocked.toggle()
                handle.view?.setDragLock(dragLocked)
            }
            mouseKey("chevron.up", nil) { handle.view?.pressButton(8, times: 3) }
            mouseKey("chevron.down", nil) { handle.view?.pressButton(16, times: 3) }
            mouseKey("plus.magnifyingglass", nil) { handle.view?.zoomBy(1.35) }
            mouseKey("minus.magnifyingglass", nil) { handle.view?.zoomBy(1 / 1.35) }
        }
        .padding(.vertical, 5)
    }

    private func mouseKey(_ icon: String, _ title: String?, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                if let title { Text(title).font(.system(size: 8.5)) }
            }
            .frame(width: 36, height: 36)
            .background(active ? Color.orange.opacity(0.75) : Color.white.opacity(0.14))
            .foregroundColor(.white)
            .cornerRadius(8)
        }
    }

    private var gestureHelp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(preferences.tr("Điều khiển bằng cảm ứng", "Touch controls")).font(.system(size: 15, weight: .bold))
            ForEach([
                preferences.tr("Chạm: nhấp trái (chạm 2 lần: nhấp đúp) · 2 ngón chạm: nhấp phải · 3 ngón: nút giữa", "Tap: left click (tap twice: double click) · two fingers: right click · three: middle"),
                preferences.tr("Cảm ứng (✋): vuốt 1 ngón = cuộn, giữ yên = chuột phải, giữ rồi kéo = kéo thả", "Touch (✋): one-finger swipe = scroll, hold = right click, hold then move = drag"),
                preferences.tr("Chế độ trackpad (nút ✋): kéo = di chuột, giữ rồi kéo = kéo thả", "Trackpad mode (✋ button): pan = move, hold then pan = drag"),
                preferences.tr("Chụm / mở: thu phóng · 2 ngón kéo khi phóng to: di chuyển vùng xem · ⋯ › Vừa khít", "Pinch: zoom · two-finger pan when zoomed: move the view · ⋯ › Fit"),
                preferences.tr("Xoay ngang: các nút chuyển sang cột bên phải, màn hình dùng hết chiều cao", "Landscape: the controls move to a column on the right, the screen keeps the full height"),
                preferences.tr("⌨︎ bàn phím iPhone; hàng phím dưới có Ctrl, Alt, ⊞, F1–F12; menu ⌘ có phím tắt", "⌨︎ iPhone keyboard; the key row has Ctrl, Alt, ⊞, F1–F12; ⌘ has shortcuts")
            ], id: \.self) { line in
                Text("• " + line).font(.system(size: 12.5))
            }
            Button(preferences.tr("Đã hiểu", "Got it")) {
                helpSeen = true
                showHelp = false
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundColor(.white)
        .padding(16)
        .background(Color.black.opacity(0.86))
        .cornerRadius(14)
        .padding(20)
    }

    /// X11 keysym of a letter key.
    private func letter(_ c: Character) -> UInt32 { UInt32(c.asciiValue ?? 0) }

    private var shortcuts: [(title: String, key: UInt32, modifiers: [UInt32])] {
        [("Ctrl + Alt + Delete", RFBKeys.delete, [RFBKeys.control, RFBKeys.alt]),
         ("Alt + Tab", RFBKeys.tab, [RFBKeys.alt]),
         ("Alt + F4", RFBKeys.function(4), [RFBKeys.alt]),
         ("Windows / Super", RFBKeys.meta, []),
         ("Super + R", letter("r"), [RFBKeys.meta]),
         ("Super + E", letter("e"), [RFBKeys.meta]),
         ("Super + D", letter("d"), [RFBKeys.meta]),
         ("Super + L", letter("l"), [RFBKeys.meta]),
         ("Ctrl + Alt + T (terminal Linux)", letter("t"), [RFBKeys.control, RFBKeys.alt]),
         ("Ctrl + Alt + F3 (TTY)", RFBKeys.function(3), [RFBKeys.control, RFBKeys.alt]),
         ("Ctrl + Alt + F1", RFBKeys.function(1), [RFBKeys.control, RFBKeys.alt]),
         ("Ctrl + Shift + Esc (Task Manager)", RFBKeys.escape, [RFBKeys.control, RFBKeys.shift]),
         ("Shift + F10 (cmd khi cài Windows)", RFBKeys.function(10), [RFBKeys.shift]),
         ("Print Screen", RFBKeys.printScreen, [])]
    }

    private var shortcutMenu: some View {
        Menu {
            ForEach(shortcuts, id: \.title) { shortcut in
                Button(shortcut.title) { session.press(shortcut.key, modifiers: shortcut.modifiers) }
            }
            Divider()
            Button(preferences.tr("Gõ nội dung clipboard", "Type the clipboard")) {
                if let text = UIPasteboard.general.string { session.type(String(text.prefix(4000))) }
            }
            if current.desktopOS == .windows {
                Button(preferences.tr("Bỏ kiểm tra TPM/Secure Boot (gõ vào cmd)", "Skip TPM/Secure Boot checks (types into cmd)")) {
                    for name in ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck"] {
                        session.type("reg add HKLM\\SYSTEM\\Setup\\LabConfig /v \(name) /t REG_DWORD /d 1 /f\n")
                    }
                }
            }
            if current.desktopOS == .linux {
                Divider()
                Button(preferences.tr("Alpine: bắt đầu cài (setup-alpine)", "Alpine: start the install (setup-alpine)")) {
                    session.type("setup-alpine\n")
                }
                Button(preferences.tr("Alpine: cài giao diện XFCE", "Alpine: install the XFCE desktop")) {
                    session.type("setup-apkrepos -c -1 && setup-desktop xfce && reboot\n")
                    note = preferences.tr("Chạy trong Alpine đã cài vào ổ đĩa (đăng nhập root trước).", "Run it in the installed Alpine (log in as root first).")
                }
                // Far lighter than a full desktop session under emulation: one small window manager and a terminal.
                Button(preferences.tr("Alpine: giao diện siêu nhẹ IceWM (thử nghiệm)", "Alpine: ultra-light IceWM desktop (experimental)")) {
                    session.type("setup-apkrepos -c -1 && setup-xorg-base && apk add icewm xterm font-dejavu && echo 'exec icewm-session' > ~/.xinitrc && echo 'Xong: go startx'\n")
                    note = preferences.tr("Chạy trong Alpine đã cài (đăng nhập root trước), xong gõ startx. Nhẹ hơn XFCE nhiều.",
                                          "Run it in the installed Alpine (log in as root first), then type startx. Much lighter than XFCE.")
                }
                Divider()
                Button(preferences.tr("Gắn thư mục chung (dự án, như máy ảo terminal)", "Mount the shared folders (projects, as in the terminal VMs)")) {
                    mountSharedFolders()
                }
                Divider()
            }
            Button(preferences.tr("Vừa khít màn hình", "Fit to screen")) { handle.view?.resetZoom() }
            Button(preferences.tr("Chụp màn hình vào Cityiscoding/root", "Screenshot into Cityiscoding/root")) { saveScreenshot() }
        } label: {
            Image(systemName: "command")
        }
    }

    private var powerMenu: some View {
        Menu {
            Button(preferences.tr("Nút nguồn (tắt máy êm)", "Power button (clean shutdown)")) { vms.pressPowerButton() }
            Button(preferences.tr("Khởi động lại (reset)", "Reset")) { vms.resetMachine() }
            if current.hasInstaller && !current.installed {
                Button(preferences.tr("Đã cài xong: rút đĩa cài đặt", "Installed: eject the installer")) {
                    Task {
                        if await vms.ejectInstaller(current) {
                            note = preferences.tr("Đã rút đĩa cài, lần sau boot từ ổ đĩa.", "Installer ejected, next boot uses the disk.")
                        } else { note = vms.lastError }
                    }
                }
            }
            Button(preferences.tr("Tắt cưỡng bức", "Force off")) { Task { await vms.stop(force: true) } }
        } label: {
            Image(systemName: "power")
        }
        .disabled(!running)
    }

    /// The unattended Debian install runs on the serial console; its progress sits over the (blank) screen.
    private var installProgress: some View {
        VStack {
            HStack(alignment: .top, spacing: 10) {
                switch setup.phase {
                case .done: Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                default: ProgressView().tint(.white)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(preferences.tr("Tự cài Linux + Xfce (không cần thao tác)", "Installing Linux + Xfce unattended"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(setup.step).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    if setup.phase.isWorking, let started = setup.startedAt {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            Text(preferences.tr("Đã chạy \(Int(context.date.timeIntervalSince(started) / 60)) phút · có thể mất 1–2 giờ; có thể thoát ra, máy vẫn cài (PiP)",
                                                "Running \(Int(context.date.timeIntervalSince(started) / 60)) min · can take 1–2 hours; you can leave, it keeps installing (PiP)"))
                                .font(.system(size: 11)).foregroundColor(.gray)
                        }
                    }
                }
                Spacer(minLength: 0)
                if setup.phase.isWorking {
                    Button(preferences.tr("Huỷ", "Cancel"), role: .destructive) { setup.cancel() }
                        .font(.system(size: 12, weight: .semibold))
                }
            }
            .foregroundColor(.white)
            .padding(12)
            .background(Color.black.opacity(0.78))
            .cornerRadius(12)
            .padding(10)
            Spacer()
        }
    }

    private var stoppedOverlay: some View {
        VStack(spacing: 10) {
            Text(preferences.tr("Máy ảo đang tắt", "The VM is off")).foregroundColor(.white)
            Button {
                Task {
                    if VMGuestSetup.canAutoInstallDesktop(current) {
                        if !(await VMGuestSetup.shared.installDesktop(current)) { note = VMGuestSetup.shared.step }
                        return
                    }
                    do {
                        try await vms.start(current, bootInstaller: !current.installed)
                    } catch {
                        note = error.localizedDescription
                    }
                }
            } label: {
                Label(preferences.tr("Khởi động", "Start"), systemImage: "play.fill")
            }
            .disabled(vms.runState.isActive || vms.startInFlight)
            if !vms.busyMessage.isEmpty { Text(vms.busyMessage).font(.system(size: 12)).foregroundColor(.gray) }
            if case .failed(let reason) = vms.runState {
                Text(reason).font(.system(size: 11)).foregroundColor(.orange).multilineTextAlignment(.center).padding(.horizontal, 24)
            }
        }
    }

    private var barKeys: [(title: String, key: UInt32, modifiers: [UInt32])] {
        var keys: [(title: String, key: UInt32, modifiers: [UInt32])] = [
            ("Esc", RFBKeys.escape, []), ("Tab", RFBKeys.tab, []), ("⌫", RFBKeys.backspace, []), ("⏎", RFBKeys.enter, []),
            ("←", RFBKeys.left, []), ("↑", RFBKeys.up, []), ("↓", RFBKeys.down, []), ("→", RFBKeys.right, []),
            ("Del", RFBKeys.delete, []), ("Home", RFBKeys.home, []), ("End", RFBKeys.end, []),
            ("PgUp", RFBKeys.pageUp, []), ("PgDn", RFBKeys.pageDown, [])]
        for n in 1...12 { keys.append(("F\(n)", RFBKeys.function(n), [])) }
        for c in "cvxzas" { keys.append(("^" + String(c).uppercased(), letter(c), [RFBKeys.control])) }
        return keys
    }

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if session.keyboardVisible && !landscape {
                    Button { session.keyboardVisible = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .background(Color.white.opacity(0.12))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                    }
                    .accessibilityLabel(preferences.tr("Ẩn bàn phím", "Hide keyboard"))
                }
                modifierKey("Ctrl", RFBKeys.control)
                modifierKey("Alt", RFBKeys.alt)
                modifierKey("⊞", RFBKeys.meta)
                modifierKey("⇧", RFBKeys.shift)
                ForEach(barKeys, id: \.title) { item in
                    key(item.title) { session.press(item.key, modifiers: item.modifiers) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(white: 0.08))
    }

    private func key(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(minWidth: 30)
                .padding(.horizontal, 8).padding(.vertical, 7)
                .background(Color.white.opacity(0.12))
                .foregroundColor(.white)
                .cornerRadius(6)
        }
    }

    private func modifierKey(_ title: String, _ sym: UInt32) -> some View {
        let held = session.heldModifiers.contains(sym)
        return Button { session.toggleModifier(sym) } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(minWidth: 30)
                .padding(.horizontal, 8).padding(.vertical, 7)
                .background(held ? Color.orange.opacity(0.7) : Color.white.opacity(0.12))
                .foregroundColor(.white)
                .cornerRadius(6)
        }
    }

    /// Leaves the script in the app's Documents (the guest's `documents` share) and types the command that runs it
    /// into the guest's focused terminal.
    private func mountSharedFolders() {
        guard vms.runningWithShares else {
            note = preferences.tr("Engine QEMU này không hỗ trợ thư mục chung (virtio-9p).", "This QEMU engine has no shared folders (virtio-9p).")
            return
        }
        let folder = VirtualMachineService.appDocuments.appendingPathComponent(GuestScripts.desktopSharesFolder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(GuestScripts.desktopShares.utf8).write(to: folder.appendingPathComponent(GuestScripts.desktopSharesFile), options: .atomic)
        } catch {
            note = error.localizedDescription
            return
        }
        session.type(GuestScripts.desktopSharesCommand)
        note = preferences.tr("Đã gõ lệnh vào cửa sổ đang chọn: mở Terminal của Linux trước. Thư mục dự án hiện ở ~/Cityiscoding, tự gắn lại mỗi lần khởi động.",
                              "Typed into the focused window: open a Linux terminal first. Projects appear in ~/Cityiscoding and mount again at every boot.")
    }

    private func saveScreenshot() {
        guard let image = handle.view?.screenshot, let data = image.pngData() else { return }
        let folder = vms.linuxHomeDirectory.appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = folder.appendingPathComponent("vm-\(formatter.string(from: Date())).png")
        do {
            try data.write(to: url)
            note = preferences.tr("Đã lưu Cityiscoding/root/screenshots", "Saved to Cityiscoding/root/screenshots")
        } catch {
            note = error.localizedDescription
        }
    }
}
