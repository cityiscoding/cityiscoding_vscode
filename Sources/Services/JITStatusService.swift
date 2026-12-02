import Foundation
import Darwin
import UIKit

/// Detects whether this process may generate executable code (JIT). iOS only allows it when a debugger is
/// attached (CS_DEBUGGED: StikDebug, SideStore, AltStore, Xcode) or when the IPA was installed with JIT
/// entitlements (TrollStore / the "Cityiscoding-JIT.ipa" build). JIT is what the terminal VM (QEMU TCG) needs; the old iSH
/// emulator had no JIT backend and, worse, turned every guest signal/timer into a host SIGUSR1 that an attached
/// StikDebug had to handle one by one (the lag seen with JIT on). JIT is therefore only requested for the VM.
@MainActor
public final class JITStatusService: ObservableObject {
    public static let shared = JITStatusService()

    public enum State: Equatable { case unknown, unavailable, debugged, entitled }

    @Published public private(set) var state: State = .unknown
    @Published public private(set) var detail: String = ""

    private static let csDebugged: UInt32 = 0x10000000
    private static let probeKey = "3012.jit.probing"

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
        VirtualMachineService.shared.jitBecameAvailable()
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

    private var bundleID: String { Bundle.main.bundleIdentifier ?? "com.cityiscoding.vscode" }

    /// iOS 26+ on chips with TXM/SPTM (A15 / M2 and newer) only gives JIT when every executable region is prepared
    /// through the debug connection, which needs a script in StikDebug. Sending the script where TXM is absent is
    /// harmless (the region is prepared anyway, then the script detaches), so "unknown" counts as present, as the
    /// StikJIT guide asks. `forceScript` covers older iOS builds that already enforce it.
    public static var txmLikely: Bool {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 else { return false }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var machine = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        let model = String(cString: machine)
        for prefix in ["iPhone", "iPad"] where model.hasPrefix(prefix) {
            let major = Int(model.dropFirst(prefix.count).prefix { $0.isNumber }) ?? 99
            // iPhone14,x = A15; iPad13,x = M1 / A14 (no TXM), iPad14,x+ = A15 mini / M2 and newer.
            return major >= 14
        }
        return true
    }

    @Published public var forceScript: Bool = UserDefaults.standard.bool(forKey: "3012.jit.forceScript") {
        didSet { UserDefaults.standard.set(forceScript, forKey: "3012.jit.forceScript") }
    }

    /// Cityiscoding sends its own JIT script with the StikDebug request.
    public var usesScript: Bool { forceScript || Self.txmLikely }

    /// The debugger currently attached was asked for by Cityiscoding with its script (this process).
    private var scriptRequestedAt: Date?
    private var lastRequestAt: Date?
    private var scriptAttachSeen = false
    /// universal.js (attached by StikDebug on its own) accepted Cityiscoding's handler during this attach.
    private var adoptedScript = false

    /// JIT enablers Cityiscoding can ask (both open source, both run Cityiscoding's script on TXM devices).
    public enum Enabler: String, CaseIterable, Identifiable {
        case automatic, stikDebug, stosDebug
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .automatic: return "Tự động"
            case .stikDebug: return "StikDebug"
            case .stosDebug: return "StosDebug"
            }
        }
    }

    @Published public var preferredEnabler: Enabler =
        Enabler(rawValue: UserDefaults.standard.string(forKey: "3012.jit.enabler") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(preferredEnabler.rawValue, forKey: "3012.jit.enabler") }
    }

    /// Query value safe inside a URL query: base64 `+`, `/` and `=` must not be read back as a space or a separator.
    private static func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func url(scheme: String, host: String, query: [(String, String)]) -> URL? {
        let q = query.map { "\($0.0)=\(encode($0.1))" }.joined(separator: "&")
        return URL(string: "\(scheme)://\(host)?\(q)")
    }

    /// StikDebug (StikJIT INTEGRATION.md): stikdebug://enable-jit?bundle-id=<id>&pid=<pid>[&script-data=<base64>].
    private var stikDebugURL: URL? {
        var query = [("bundle-id", bundleID), ("pid", String(getpid()))]
        if usesScript { query.append(("script-data", StikDebugJITScript.base64)) }
        return Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
    }

    /// StosDebug (stossy11/StosDebug, URLScheme.swift `EnableJIT`):
    /// stosdebug://enableJIT?bundleId=<id>&appName=<name>&pid=<pid>&relaunchApp=false[&script=<base64>].
    /// `relaunchApp=false` keeps this process (StosDebug would otherwise relaunch Cityiscoding); StosDebug runs the script
    /// only where it detects TXM, like StikDebug.
    private var stosDebugURL: URL? {
        var query = [("bundleId", bundleID), ("appName", AppBrand.name), ("pid", String(getpid())), ("relaunchApp", "false")]
        if usesScript { query.append(("script", StikDebugJITScript.base64)) }
        return Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
    }

    /// Starts Cityiscoding again with JIT (used to move a running no-JIT VM to the JIT engine). StosDebug relaunches
    /// the app itself (`relaunchApp=true`); StikDebug launches it by bundle id once this process has ended. Without
    /// an enabler (TrollStore JIT) the app just closes and the user opens it again.
    public func relaunchWithJIT() {
        var url: URL?
        switch activeEnabler {
        case .stosDebug?:
            var query = [("bundleId", bundleID), ("appName", AppBrand.name), ("relaunchApp", "true")]
            if usesScript { query.append(("script", StikDebugJITScript.base64)) }
            url = Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
        case .some:
            var query = [("bundle-id", bundleID)]
            // The relaunched process gets a debugger it did not ask for: make sure it runs Cityiscoding's script.
            if usesScript { query.append(("script-data", StikDebugJITScript.base64)) }
            url = Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
        case nil:
            url = nil
        }
        if let url { UIApplication.shared.open(url) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (url == nil ? 0.3 : 1.5)) {
            AppDiagnosticLog.shared.record("app", "intentional JIT relaunch")
            AppDiagnosticLog.shared.endSession()
            AppDiagnosticLog.shared.flush()
            UserDefaults.standard.synchronize()
            // `_exit`, not `exit`: the loaded QEMU libraries register exit handlers that are not safe to run from
            // here, which showed up as a crash on the way out.
            _exit(0)
        }
    }

    private static func installed(_ scheme: String) -> Bool {
        guard let url = URL(string: "\(scheme)://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    public var stikDebugInstalled: Bool { Self.installed("stikdebug") }
    public var stosDebugInstalled: Bool { Self.installed("stosdebug") }

    /// The enabler a request goes to: the chosen one when installed, otherwise whichever is installed.
    public var activeEnabler: Enabler? {
        switch preferredEnabler {
        case .stikDebug where stikDebugInstalled: return .stikDebug
        case .stosDebug where stosDebugInstalled: return .stosDebug
        default:
            if stikDebugInstalled { return .stikDebug }
            if stosDebugInstalled { return .stosDebug }
            return nil
        }
    }

    /// Makes JIT usable for one QEMU start. Returns nil when QEMU may start, or what is wrong.
    ///
    /// - TXM (script mode): QEMU executes `brk #0x69` only while a debugger is attached, and the script detaches after
    ///   that one region, so every start needs a fresh attach by StikDebug running Cityiscoding's script.
    /// - Otherwise: JIT must be on (CS_DEBUGGED or the entitlement) and no debugger may still be attached: QEMU's
    ///   `brk` would stop the whole app under a debugger that has no script (Xcode, a plain attach).
    public func prepareForQEMU(status: @escaping (String) -> Void) async -> String? {
        refresh()
        if state == .entitled { return nil }
        if usesScript {
            if debuggerAttached {
                // Attached after Cityiscoding's own request (its script stays until QEMU's code buffer is prepared).
                if scriptRequestedAt != nil || scriptAttachSeen {
                    scriptAttachSeen = true
                    scriptRequestedAt = nil
                    return nil
                }
                // StikDebug launched Cityiscoding itself (usually with universal.js): hand it Cityiscoding's brk #0x69 handler.
                status("Debugger (StikDebug / StosDebug) đang gắn sẵn: đang trao cho script của nó cách chuẩn bị vùng JIT của QEMU…")
                var adopted = adoptedScript
                if !adopted {
                    // The probe is a `brk`: a debugger whose script does not answer it can take the app down. If that
                    // happened (the mark is still there), do not try again for a while.
                    let crashed = UserDefaults.standard.double(forKey: Self.probeKey)
                    if crashed > 0, Date().timeIntervalSince1970 - crashed < 12 * 3600 {
                        return "Lần trước app bị tắt khi nhận script JIT của debugger đang gắn sẵn. Hãy đóng hẳn Cityiscoding, mở thẳng từ màn hình chính (không mở từ StikDebug) rồi khởi động máy ảo để Cityiscoding tự gửi script của mình."
                    }
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.probeKey)
                    UserDefaults.standard.synchronize()
                    adopted = await StikDebugJITScript.adoptAttachedScript()
                    UserDefaults.standard.removeObject(forKey: Self.probeKey)
                }
                if adopted {
                    adoptedScript = true
                    scriptAttachSeen = true
                    return nil
                }
                return "Một debugger đang gắn vào Cityiscoding nhưng script của nó không nhận lệnh JIT của Cityiscoding (chỉ universal.js của StikDebug / StosDebug và script của Cityiscoding làm được). Hãy đóng hẳn Cityiscoding, mở lại rồi bấm Cài đặt / Khởi động để Cityiscoding tự mở StikDebug / StosDebug kèm script."
            }
            scriptAttachSeen = false
            adoptedScript = false
            let pending = scriptRequestedAt.map { Date().timeIntervalSince($0) < 60 } ?? false
            if !pending {
                status("Đang mở \(activeEnabler?.title ?? "StikDebug") để bật JIT (kèm script iOS 26 của Cityiscoding)…")
                guard requestEnable() else {
                    return "Không thấy StikDebug hay StosDebug. Trên iOS 26 cần một trong hai (mã nguồn mở) để bật JIT cho máy ảo."
                }
            }
            status("Chờ \(enabler.isEmpty ? "StikDebug" : enabler) gắn vào Cityiscoding… (quay lại Cityiscoding sau khi nó báo xong)")
            if await waitUntil(seconds: 180, { self.debuggerAttached }) {
                scriptAttachSeen = true
                scriptRequestedAt = nil
                return nil
            }
            scriptRequestedAt = nil
            return "\(enabler.isEmpty ? "StikDebug" : enabler) chưa gắn vào Cityiscoding sau 3 phút. Kiểm tra file pairing, VPN (LocalDevVPN) rồi thử lại."
        }
        if !isEnabled {
            status("Đang mở \(activeEnabler?.title ?? "StikDebug") để bật JIT…")
            guard requestEnable() else {
                return "JIT đang tắt và không thấy StikDebug / StosDebug. Bật JIT cho Cityiscoding bằng StikDebug, StosDebug, SideStore, AltStore hoặc cài bằng TrollStore."
            }
            guard await waitUntil(seconds: 180, { self.refresh(); return self.isEnabled }) else {
                return "JIT vẫn chưa bật sau 3 phút."
            }
        }
        if debuggerAttached {
            status("Chờ debugger tách khỏi Cityiscoding…")
            guard await waitUntil(seconds: 20, { !self.debuggerAttached }) else {
                return "Một debugger vẫn đang gắn vào Cityiscoding. QEMU sẽ dừng cả app ở lệnh chuẩn bị JIT; hãy tách debugger (hoặc bật “Luôn gửi script JIT”) rồi thử lại."
            }
        }
        return nil
    }

    private func waitUntil(seconds: Double, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return condition()
    }

    /// Opens the first installed enabler (at most 2 automatic attempts per launch, so it never loops).
    public func autoRequestIfNeeded() {
        // Only the QEMU terminal VM benefits from JIT; without it, never bring a debugger in for nothing.
        // Returning from StikDebug before it finished attaching must not open it a second time.
        if let last = lastRequestAt, Date().timeIntervalSince(last) < 60 { return }
        guard autoEnable, !isEnabled, attempts < 2,
              AlpineRuntimeService.shared.usesVM, VirtualMachineService.shared.primary != nil,
              VirtualMachineService.shared.cpuMode != .interpreter else { return }
        requestEnable()
    }

    /// Asked by the VM screens right before a start; not limited by the automatic-attempt counter.
    public func requestForVirtualMachine() {
        refresh()
        // TXM: each QEMU start needs StikDebug attached with the script, even when CS_DEBUGGED is already set.
        if usesScript ? debuggerAttached : isEnabled { return }
        if !requestEnable() {
            detail = "Không thấy StikDebug / StosDebug. Hãy bật JIT cho Cityiscoding bằng StikDebug, StosDebug, SideStore, AltStore hoặc cài bằng TrollStore."
        }
    }

    /// A debugger is attached right now (P_TRACED). With Cityiscoding's script, StikDebug stays attached only until QEMU's
    /// code buffer is prepared.
    public var debuggerAttached: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return false }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    @discardableResult
    public func requestEnable() -> Bool {
        let target = activeEnabler
        guard let target, let url = (target == .stosDebug ? stosDebugURL : stikDebugURL) else {
            enabler = ""
            return false
        }
        attempts += 1
        enabler = target.title
        if usesScript { scriptRequestedAt = Date() }
        lastRequestAt = Date()
        UIApplication.shared.open(url)
        // StikDebug attaches while Cityiscoding is in the background; re-check shortly after returning.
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
            detail = usesScript
                ? "JIT đang bật. iOS 26 (TXM): mỗi lần khởi động máy ảo, Cityiscoding mở StikDebug / StosDebug kèm script để chuẩn bị vùng JIT (hoặc dùng script đang gắn sẵn)."
                : "JIT đang bật (có debugger/JIT enabler gắn vào)."
        } else if Self.probeMapJIT() {
            state = .entitled
            detail = "JIT khả dụng nhờ entitlement (TrollStore)."
        } else {
            state = .unavailable
            if usesScript {
                detail = "JIT chưa bật. Trên iOS 26 (TXM), Cityiscoding tự mở StikDebug / StosDebug kèm script JIT của mình mỗi lần khởi động máy ảo."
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
