import Foundation
import Darwin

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
            detail = "JIT khả dụng nhờ entitlement (TrollStore / bản 3012-JIT)."
        } else {
            state = .unavailable
            detail = "JIT chưa bật. Bật bằng StikDebug/SideStore/AltStore, hoặc cài bản 3012-JIT.ipa bằng TrollStore."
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
