import Foundation
import Darwin
import UIKit

/// Detects whether this process may generate executable code (JIT). iOS only allows it when a debugger is
/// attached (CS_DEBUGGED: StikDebug, SideStore, AltStore, Xcode) or when the IPA was installed with JIT
/// entitlements (TrollStore / the "3012-JIT.ipa" build). Note: the iSH x86 emulator has no JIT backend, so this
/// speeds up JavaScriptCore (extension/bot runtimes), not the Alpine emulation itself.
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

    private var enablerCandidates: [(name: String, url: String)] {
        let id = bundleID
        return [
            ("StikDebug", "stikjit://enable-jit?bundle-id=\(id)"),
            ("SideStore", "sidestore://enable-jit?bundle-id=\(id)"),
            ("AltStore", "altstore://enable-jit?bundle-id=\(id)")
        ]
    }

    /// Opens the first installed enabler (at most 2 automatic attempts per launch, so it never loops).
    public func autoRequestIfNeeded() {
        guard autoEnable, !isEnabled, attempts < 2 else { return }
        requestEnable()
    }

    @discardableResult
    public func requestEnable() -> Bool {
        for c in enablerCandidates {
            guard let url = URL(string: c.url), UIApplication.shared.canOpenURL(url) else { continue }
            attempts += 1
            enabler = c.name
            UIApplication.shared.open(url)
            return true
        }
        enabler = ""
        return false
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
        let probe = Self.probeMapJIT()
        if debugged {
            state = .debugged
            detail = "JIT đang bật (có debugger/JIT enabler gắn vào)."
        } else if probe {
            state = .entitled
            detail = "JIT khả dụng nhờ entitlement (TrollStore)."
        } else {
            state = .unavailable
            detail = "JIT chưa bật. Cần StikDebug/SideStore/AltStore (hoặc TrollStore) để cấp JIT — app sẽ tự yêu cầu khi có."
        }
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
