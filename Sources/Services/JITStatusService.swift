import Foundation
import Darwin
import UIKit

/// Detects whether this process may generate executable code (JIT). iOS only allows it when a debugger is
/// attached (CS_DEBUGGED: StikDebug, SideStore, AltStore, Xcode) or when the IPA was installed with JIT
/// entitlements (TrollStore / the "3012-JIT.ipa" build). JIT is what the terminal VM (QEMU TCG) needs; the old iSH
/// emulator had no JIT backend and, worse, turned every guest signal/timer into a host SIGUSR1 that an attached
/// StikDebug had to handle one by one (the lag seen with JIT on). JIT is therefore only requested for the VM.
@MainActor
public final class JITStatusService: ObservableObject {
    public static let shared = JITStatusService()

    public enum State: Equatable { case unknown, unavailable, debugged, entitled }

    @Published public private(set) var state: State = .unknown
    @Published public private(set) var detail: String = ""

    private static let csDebugged: UInt32 = 0x10000000

    public var isEnabled: Bool { state == .debugged || state == .entitled }

    /// Ask an installed JIT enabler (StikDebug / SideStore / AltStore) to attach automatically.
    @Published public var autoEnable: Bool = UserDefaults.standard.object(forKey: "3012.jit.auto") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoEnable, forKey: "3012.jit.auto") }
    }
    @Published public private(set) var enabler: String = ""
    private var attempts = 0
    private var observing = false

    /// Shown once as a banner when JIT is found active (at launch, or as soon as StikDebug attaches).
    public struct Banner: Equatable, Identifiable {
        public let id = UUID()
        public let state: State
    }
    @Published public private(set) var banner: Banner?
    private var announced = false

    public func dismissBanner() { banner = nil }

    private func announceIfNeeded() {
        guard isEnabled else {
            announced = false
            banner = nil
            return
        }
        guard !announced else { return }
        announced = true
        let shown = Banner(state: state)
        banner = shown
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            if self.banner?.id == shown.id { self.banner = nil }
        }
    }

    /// Call once at launch: detects JIT now, on every return to foreground, and requests it when missing.
    public func start() {
        refresh()
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refresh()
                    self.autoRequestIfNeeded()
                }
            }
        }
        autoRequestIfNeeded()
    }

    private var bundleID: String { Bundle.main.bundleIdentifier ?? "com.dev.app3012" }

    /// Official StikDebug request (StikJIT INTEGRATION.md): stikdebug://enable-jit?bundle-id=<id>&pid=<pid>.
    /// On TXM/SPTM devices (iOS 26+, A15+) StikDebug additionally needs a script matching the app's JIT allocator;
    /// 3012 does not ship a custom JIT allocator, so only the debugger attach is requested.
    private var stikDebugURL: URL? {
        var c = URLComponents()
        c.scheme = "stikdebug"
        c.host = "enable-jit"
        c.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleID),
            URLQueryItem(name: "pid", value: String(getpid()))
        ]
        return c.url
    }

    /// Opens the first installed enabler (at most 2 automatic attempts per launch, so it never loops).
    public func autoRequestIfNeeded() {
        // Only the QEMU terminal VM benefits from JIT; without it, never bring a debugger in for nothing.
        guard autoEnable, !isEnabled, attempts < 2,
              AlpineRuntimeService.shared.usesVM, VirtualMachineService.shared.primary != nil else { return }
        requestEnable()
    }

    /// Asked by the VM screens right before a start; not limited by the automatic-attempt counter.
    public func requestForVirtualMachine() {
        refresh()
        guard !isEnabled else { return }
        if !requestEnable() {
            detail = "Không thấy StikDebug. Hãy bật JIT cho 3012 bằng StikDebug / SideStore / AltStore hoặc cài bằng TrollStore."
        }
    }

    /// A debugger (StikDebug on iOS 26 / TXM stays attached to serve JIT requests) is attached right now.
    public var debuggerAttached: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    @discardableResult
    public func requestEnable() -> Bool {
        guard let url = stikDebugURL, UIApplication.shared.canOpenURL(url) else {
            enabler = ""
            return false
        }
        attempts += 1
        enabler = "StikDebug"
        UIApplication.shared.open(url)
        // StikDebug attaches while 3012 is in the background; re-check shortly after returning.
        for delay in [2.0, 5.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh() }
        }
        return true
    }

    public func refresh() {
        var flags: UInt32 = 0
        typealias CsopsFn = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        var debugged = false
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") {
            let csops = unsafeBitCast(sym, to: CsopsFn.self)
            if csops(getpid(), 0, &flags, MemoryLayout<UInt32>.size) == 0 {
                debugged = flags & Self.csDebugged != 0
            }
        }
        if debugged {
            state = .debugged
            detail = "JIT đang bật (có debugger/JIT enabler gắn vào)."
        } else if Self.probeMapJIT() {
            state = .entitled
            detail = "JIT khả dụng nhờ entitlement (TrollStore)."
        } else {
            state = .unavailable
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
                detail = "JIT chưa bật. iOS 26+ (TXM) cần StikDebug kèm giao thức JIT trong app — 3012 chưa hỗ trợ phần này, JIT có thể không bật dù StikDebug đã gắn vào."
            } else {
                detail = "JIT chưa bật. Cần StikDebug (hoặc SideStore/AltStore/TrollStore) để cấp JIT — app sẽ tự yêu cầu khi có."
            }
        }
        announceIfNeeded()
    }

    /// Tries to map RWX memory the way a JIT does.
    nonisolated private static func probeMapJIT() -> Bool {
        let size = 16 * 1024
        let flags = MAP_PRIVATE | MAP_ANON | 0x800 // MAP_JIT
        let p = mmap(nil, size, PROT_READ | PROT_WRITE | PROT_EXEC, flags, -1, 0)
        guard p != MAP_FAILED, let p else { return false }
        munmap(p, size)
        return true
    }
}
