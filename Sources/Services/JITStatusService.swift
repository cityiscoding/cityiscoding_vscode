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
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.noteReturn() }
            }
        }
        // Not before the first screen is up: the app would leave for StikDebug while it is still launching.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.launchSettled = true
            self.autoRequestIfNeeded()
        }
    }

    /// Set 1.5 s after `start()`; the first `didBecomeActive` of a launch comes before it.
    private var launchSettled = false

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

    /// When Cityiscoding last asked StikDebug / StosDebug to attach with its script (this process).
    private var scriptRequestedAt: Date?
    private var lastRequestAt: Date?
    /// The nonce Cityiscoding's script of the latest request writes into the app once it is attached (0: none).
    private var requestNonce: UInt64 = 0
    /// universal.js (attached by StikDebug / StosDebug on its own) accepted Cityiscoding's handler during this attach.
    private var adoptedScript = false
    private var releasing = false
    /// Whether `refresh()` last saw a debugger attached (its changes are logged).
    private var sawDebugger = false
    /// Asks Cityiscoding's script to detach once it has stayed attached `idleAttachLimit` seconds with no VM start.
    private var idleRelease: Task<Void, Never>?
    /// How long Cityiscoding's script may stay attached with no VM start using it. While a debugger is attached, every
    /// stop of the app waits for StikDebug / StosDebug, which run in the background then, where iOS may suspend or end
    /// them (and a debugger that goes away takes the app with it). A VM start asks again when it needs one.
    private static let idleAttachLimit: UInt64 = 60

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("jit", text, level: level)
    }

    /// Cityiscoding's own script (of the latest request) is attached right now: it marked the app after attaching
    /// and clears the mark before it detaches. Any other attached debugger may run a script that answers QEMU's
    /// `brk #0x69` with an error (StikDebug's universal.js) or not at all.
    public var ownScriptAttached: Bool {
        requestNonce != 0 && debuggerAttached && a3012_jit_marker_read() == requestNonce
    }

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

    /// The script for a request from this process: it marks the app with `nonce` once attached.
    private func scriptData(nonce: UInt64) -> String {
        StikDebugJITScript.base64(markerAddress: a3012_jit_marker_address(), reportAddress: a3012_jit_report_address(),
                                  nonce: nonce, pid: getpid())
    }

    /// StikDebug (StikJIT INTEGRATION.md): stikdebug://enable-jit?bundle-id=<id>&pid=<pid>[&script-data=<base64>].
    private func stikDebugURL(nonce: UInt64) -> URL? {
        var query = [("bundle-id", bundleID), ("pid", String(getpid()))]
        if usesScript { query.append(("script-data", scriptData(nonce: nonce))) }
        return Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
    }

    /// StosDebug (stossy11/StosDebug, URLScheme.swift `EnableJIT`):
    /// stosdebug://enableJIT?bundleId=<id>&appName=<name>&pid=<pid>&relaunchApp=false[&script=<base64>].
    /// `relaunchApp=false` keeps this process (StosDebug would otherwise relaunch Cityiscoding); StosDebug runs the script
    /// only where it detects TXM, like StikDebug.
    private func stosDebugURL(nonce: UInt64) -> URL? {
        var query = [("bundleId", bundleID), ("appName", AppBrand.name), ("pid", String(getpid())), ("relaunchApp", "false")]
        if usesScript { query.append(("script", scriptData(nonce: nonce))) }
        return Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
    }

    /// The script for the relaunched process: no mark (another process, another address). The new process finds it
    /// attached without its mark and asks it through `brk #0xf00d` (x16 = 2), which this script answers.
    private static var relaunchScriptData: String {
        StikDebugJITScript.base64(markerAddress: 0, reportAddress: 0, nonce: 0, pid: 0)
    }

    /// Starts Cityiscoding again with JIT (used to move a running no-JIT VM to the JIT engine). StosDebug relaunches
    /// the app itself (`relaunchApp=true`); StikDebug launches it by bundle id once this process has ended. Without
    /// an enabler (TrollStore JIT) the app just closes and the user opens it again.
    public func relaunchWithJIT() {
        var url: URL?
        switch activeEnabler {
        case .stosDebug?:
            var query = [("bundleId", bundleID), ("appName", AppBrand.name), ("relaunchApp", "true")]
            if usesScript { query.append(("script", Self.relaunchScriptData)) }
            url = Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
        case .some:
            var query = [("bundle-id", bundleID)]
            // The relaunched process gets a debugger it did not ask for: make sure it runs Cityiscoding's script.
            if usesScript { query.append(("script-data", Self.relaunchScriptData)) }
            url = Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
        case nil:
            url = nil
        }
        if let url { UIApplication.shared.open(url) }
        log("relaunch with JIT via \(activeEnabler?.title ?? "none")")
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
    /// - TXM (script mode): QEMU executes `brk #0x69` only while a debugger is attached, and only a script that
    ///   prepares that region may be attached then: Cityiscoding's own (it marks the app, `ownScriptAttached`), or a
    ///   universal.js that took Cityiscoding's handler. StikDebug's universal.js on its own (2026-03-29) answers 0x69
    ///   with 0xE0000069 and leaves the region unprepared, so QEMU's translated code cannot run, and under it a Swift
    ///   trap freezes the app (it never steps over a `brk` it does not know). Until 8.5.0 any debugger attached
    ///   after a request was taken for Cityiscoding's script: the likely cause of the freeze, then the crash, after
    ///   connecting from StikDebug / StosDebug. An attached debugger is no longer taken on trust.
    /// - Otherwise: JIT must be on (CS_DEBUGGED or the entitlement) and no debugger may still be attached: QEMU's
    ///   `brk` would stop the whole app under a debugger that has no script (Xcode, a plain attach).
    public func prepareForQEMU(status: @escaping (String) -> Void) async -> String? {
        refresh()
        if state == .entitled { return nil }
        if usesScript {
            if debuggerAttached {
                return await attachedScriptServesQEMU(status: status)
            }
            adoptedScript = false
            let pending = scriptRequestedAt.map { Date().timeIntervalSince($0) < 60 } ?? false
            if !pending {
                status("Đang mở \(activeEnabler?.title ?? "StikDebug") để bật JIT (kèm script iOS 26 của Cityiscoding)…")
                guard requestEnable() else {
                    return "Không thấy StikDebug hay StosDebug. Trên iOS 26 cần một trong hai (mã nguồn mở) để bật JIT cho máy ảo."
                }
            }
            status("Chờ \(enabler.isEmpty ? "StikDebug" : enabler) gắn vào Cityiscoding… (quay lại Cityiscoding sau khi nó báo xong)")
            guard await waitUntil(seconds: 180, { self.debuggerAttached }) else {
                scriptRequestedAt = nil
                log("no debugger attached within 3 min", level: "warning")
                return "\(enabler.isEmpty ? "StikDebug" : enabler) chưa gắn vào Cityiscoding sau 3 phút. Kiểm tra file pairing, VPN (LocalDevVPN) rồi thử lại."
            }
            scriptRequestedAt = nil
            return await attachedScriptServesQEMU(status: status)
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

    /// TXM, a debugger is attached: nil when its script will prepare QEMU's code buffer, otherwise why the JIT engine
    /// must not start under it (the caller runs the VM without JIT in automatic mode).
    private func attachedScriptServesQEMU(status: @escaping (String) -> Void) async -> String? {
        // Cityiscoding's script marks the app right after `vAttach`, a moment after P_TRACED appears. Without a
        // request from this process (StikDebug relaunched it) there is no mark to wait for.
        if requestNonce != 0, await waitUntil(seconds: 3, interval: 0.1, { self.ownScriptAttached }) {
            log("Cityiscoding's script is attached")
            return nil
        }
        if adoptedScript { return nil }
        log("a debugger without Cityiscoding's script is attached (connected from StikDebug / StosDebug, or relaunched)")
        // The probe is a `brk`: a debugger whose script never answers it keeps the whole app stopped. If that
        // happened (the mark is still there), do not try again for a while.
        let crashed = UserDefaults.standard.double(forKey: Self.probeKey)
        if crashed > 0, Date().timeIntervalSince1970 - crashed < 12 * 3600 {
            return "Lần trước app bị tắt khi nhận script JIT của debugger đang gắn sẵn. Hãy đóng hẳn Cityiscoding, mở thẳng từ màn hình chính (không mở hay kết nối từ trong StikDebug / StosDebug) rồi khởi động máy ảo để Cityiscoding tự gửi script của mình."
        }
        status("Debugger (StikDebug / StosDebug) đang gắn sẵn với script của nó: đang trao cho script đó cách chuẩn bị vùng JIT của QEMU…")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.probeKey)
        UserDefaults.standard.synchronize()
        let answer = await StikDebugJITScript.adoptAttachedScript()
        UserDefaults.standard.removeObject(forKey: Self.probeKey)
        switch answer {
        case .adopted:
            adoptedScript = true
            log("the attached script took Cityiscoding's QEMU handler")
            return nil
        case .refused:
            // It stepped over the call (a universal-protocol script) but cannot serve QEMU: let it go, so no
            // debugger stays attached for nothing (a crash under it would freeze the app instead).
            log("the attached script refused Cityiscoding's QEMU handler; asking it to detach", level: "warning")
            let released = await StikDebugJITScript.requestDetach()
            log(released ? "detach answered" : "detach not answered", level: released ? "info" : "warning")
            refresh()
        case .noAnswer:
            log("the attached script did not answer within 5 s", level: "warning")
        }
        return "Debugger đang gắn vào Cityiscoding chạy script khác (thường là universal.js khi kết nối từ trong StikDebug / StosDebug), script đó không chuẩn bị được vùng JIT của QEMU nên lần này máy ảo không dùng JIT. Để có JIT: đóng hẳn Cityiscoding, mở lại từ màn hình chính rồi khởi động máy ảo; Cityiscoding sẽ tự mở StikDebug / StosDebug kèm script của mình."
    }

    /// The debugger attached to this process can no longer be used for JIT (the no-JIT engine is loaded: one
    /// engine per process): Cityiscoding's own script, or a universal.js that took its handler, is asked to detach
    /// (`brk #0xf00d`, x16 = 0, which both answer). Every signal is a round trip through an attached debugger, and
    /// under universal.js a crash would freeze the app. A debugger whose script is unknown is left alone.
    public func releaseDebuggerIfUnneeded(reason: String) {
        guard usesScript, debuggerAttached, !releasing, ownScriptAttached || adoptedScript else { return }
        releasing = true
        log("asking the attached script to detach: \(reason)")
        Task { @MainActor in
            let answered = await StikDebugJITScript.requestDetach()
            self.releasing = false
            self.adoptedScript = false
            self.log(answered ? "detached" : "detach not answered", level: answered ? "info" : "warning")
            self.refresh()
        }
    }

    /// Logs a debugger that came or went since the last look; one that came is released when idle.
    private func noteDebuggerState() {
        let attached = debuggerAttached
        guard attached != sawDebugger else { return }
        sawDebugger = attached
        if attached {
            log("debugger attached" + (ownScriptAttached ? " (Cityiscoding's script)" : ""))
            if usesScript { releaseWhenIdle() }
        } else {
            idleRelease?.cancel()
            idleRelease = nil
            log("debugger detached")
        }
    }

    /// Cityiscoding's script was seen attached: unless a VM start uses it, it is asked to detach after
    /// `idleAttachLimit` seconds.
    private func releaseWhenIdle() {
        idleRelease?.cancel()
        idleRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleAttachLimit * 1_000_000_000)
            guard let self, !Task.isCancelled, self.debuggerAttached else { return }
            if VirtualMachineService.shared.startInFlight {
                // A start is preparing QEMU with it right now: look again later.
                self.releaseWhenIdle()
                return
            }
            self.releaseDebuggerIfUnneeded(reason: "no VM start used it within \(Self.idleAttachLimit) s")
        }
    }

    /// Logs the report Cityiscoding's script left when it detached (once per detach).
    func collectScriptReport() {
        let raw = a3012_jit_report_take()
        guard raw != 0 else { return }
        guard let report = StikDebugJITScript.Report(raw: raw) else {
            log(String(format: "unreadable report from the JIT script: 0x%016llx", raw), level: "warning")
            return
        }
        log(report.summary, level: report.expected ? "info" : "warning")
    }

    /// Back in Cityiscoding (willEnterForeground) soon after a request, or with a debugger attached: logs how far the
    /// attach got. A Debug.txt that ends right after this line shows the app was stopped from here on.
    private func noteReturn() {
        let attached = debuggerAttached
        let sinceRequest = lastRequestAt.map { Date().timeIntervalSince($0) }
        guard attached || (sinceRequest ?? .infinity) < 600 else { return }
        let after = sinceRequest.map { " \(AppHealthMonitor.duration($0)) after asking \(enabler.isEmpty ? "the JIT enabler" : enabler)" } ?? ""
        let state: String
        if !attached {
            state = "no debugger attached"
        } else if ownScriptAttached {
            state = "Cityiscoding's script attached"
        } else {
            state = requestNonce != 0 ? "a debugger attached, no mark from Cityiscoding's script yet" : "a debugger attached"
        }
        log("back in Cityiscoding\(after): \(state)")
    }

    private func waitUntil(seconds: Double, interval: Double = 0.5, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if condition() { return true }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return condition()
    }

    /// Opens the first installed enabler (at most 2 automatic attempts per launch, so it never loops).
    public func autoRequestIfNeeded() {
        // iOS 26 (TXM): a debugger only helps while a VM start prepares QEMU's code buffer, and that start asks by
        // itself (prepareForQEMU). Asked for ahead of time it would stay attached for nothing, and the app stops at
        // every signal until it detaches.
        if usesScript { return }
        // Only the QEMU terminal VM benefits from JIT; without it, never bring a debugger in for nothing.
        // Returning from StikDebug before it finished attaching must not open it a second time.
        if let last = lastRequestAt, Date().timeIntervalSince(last) < 60 { return }
        // A VM start in progress asks by itself (prepareForQEMU), with its own wait for the attach.
        guard launchSettled, autoEnable, !isEnabled, attempts < 2,
              AlpineRuntimeService.shared.usesVM, VirtualMachineService.shared.primary != nil,
              VirtualMachineService.shared.cpuMode != .interpreter,
              !VirtualMachineService.shared.startInFlight,
              // A VM already running without JIT cannot use it in this process (one engine per process): its
              // "restart with JIT" relaunches through StikDebug anyway.
              !VirtualMachineService.shared.runState.isActive else { return }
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
        // Seen detached now, so the attach this request brings is noticed (and released when idle).
        noteDebuggerState()
        let target = activeEnabler
        let nonce = UInt64.random(in: 1...UInt64.max)
        guard let target, let url = (target == .stosDebug ? stosDebugURL(nonce: nonce) : stikDebugURL(nonce: nonce)) else {
            enabler = ""
            return false
        }
        attempts += 1
        enabler = target.title
        if usesScript {
            scriptRequestedAt = Date()
            // A mark left by an earlier request's script must not count for this one.
            requestNonce = nonce
        }
        lastRequestAt = Date()
        log("asking \(target.title) to attach" + (usesScript ? " with Cityiscoding's script" : ""))
        UIApplication.shared.open(url)
        // StikDebug attaches while Cityiscoding is in the background; re-check shortly after returning.
        for delay in [2.0, 5.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh() }
        }
        return true
    }

    public func refresh() {
        noteDebuggerState()
        collectScriptReport()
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
