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
        adoptLaunchIntent()
        refresh()
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refresh()
                    self.releaseIfNoStartCame()
                    self.autoRequestIfNeeded()
                }
            }
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.noteReturn() }
            }
            NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.noteLeaving() }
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

    // MARK: - JIT from the first instruction (UTM's model)
    //
    // UTM (v5.0.9-2, the release whose QEMU this app embeds) settles JIT once, in `Main.main()` before any UI, and never
    // asks StikDebug from a running process: StikDebug launches UTM itself (`debugApp(withBundleID:)`: a new process,
    // started suspended) with `legacy.js` attached, which waits for QEMU's `brk #0x69`, prepares the region and
    // detaches. Cityiscoding asked StikDebug to attach to the *running* process instead (`pid` in the URL; StikDebug
    // first brings the app back on screen, then `vAttach`). Debug.txt of 8.6.2 (2026-12-06, iPhone15,3, iOS 26.2):
    // every such StikDebug request ended with the process never heard from again (sessions 9BBF4A2C, 472922D8,
    // A03857CA, attach-only and VM-start scripts alike), while StosDebug, which always launches a new suspended
    // process (DeviceManager.startDebugApp `else if let bundleID` branch), produced the only working JIT start
    // (session DB24BB8F: "debugger attached at launch", QEMU and QMP up). So on TXM a request now launches
    // Cityiscoding anew through the enabler, as UTM is launched; this process saves its state and ends first.

    /// What a JIT request asked for, kept across the launch it causes.
    private struct LaunchIntent: Codable {
        let at: Date
        let forVMStart: Bool
        let enabler: String
    }
    private static let launchIntentKey = "3012.jit.launchIntent"
    /// A launch this long after the request is not the one it asked for (the enabler waits up to 20 s for its tunnel,
    /// and may ask the user to confirm).
    private static let launchIntentWindow: Double = 300
    /// How long a script attached at launch waits for the VM start that the launch was for before it is let go.
    private static let launchGrace: Double = 30

    /// This launch came from a JIT request of the previous process, for a VM start.
    private(set) var launchedForJIT = false
    /// Set once the first start of such a launch was told that no debugger came: a later start may ask again.
    private var launchRetryAllowed = false
    /// This process asked for a JIT launch and is about to end.
    private var launchRequested = false
    /// A debugger attached at launch for a VM start stays until this time even with no start in flight yet.
    private var launchGraceUntil: Date?
    /// What the VM start that asks for JIT was doing, so the new process carries on with it (`openInitialVM`).
    var resumeAfterRelaunch: VMOpenRequest?

    /// At launch: the request the previous process left. The debugger attached now (P_TRACED from the first
    /// instruction: the enabler launched this process suspended and attached before it ran) is the script it carried.
    private func adoptLaunchIntent() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.launchIntentKey) else { return }
        defaults.removeObject(forKey: Self.launchIntentKey)
        guard let intent = try? JSONDecoder().decode(LaunchIntent.self, from: data) else { return }
        let age = Date().timeIntervalSince(intent.at)
        guard age >= 0, age < Self.launchIntentWindow else { return }
        launchedForJIT = intent.forVMStart
        enabler = intent.enabler
        lastRequestAt = intent.at
        let attached = debuggerAttached
        requestAnswered = attached
        if attached, intent.forVMStart {
            // Taken by noteDebuggerState (from refresh) as the script this request carried.
            scriptRequestedAt = intent.at
            launchGraceUntil = Date().addingTimeInterval(Self.launchGrace)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64((Self.launchGrace + 1) * 1_000_000_000))
                self.releaseIfNoStartCame()
            }
        }
        log("launched by \(intent.enabler) \(AppHealthMonitor.duration(age)) after asking"
            + (intent.forVMStart ? " for a VM start" : "")
            + (attached ? ": debugger attached at launch" : ": no debugger attached (the enabler did not attach, or the app was opened by hand)"),
            level: attached ? "info" : "warning")
    }

    /// Cityiscoding's script attached at launch, and the VM start it was for never came (no VM installed, the start
    /// failed before asking): it is let go once the app is on screen, where StikDebug / StosDebug still answer.
    private func releaseIfNoStartCame() {
        guard let until = launchGraceUntil, Date() >= until else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        launchGraceUntil = nil
        guard !VirtualMachineService.shared.startInFlight else { return }
        releaseDebuggerIfUnneeded(reason: "no VM start came \(Int(Self.launchGrace)) s after the JIT launch")
    }

    /// The app is leaving the screen. A debugger still attached then is what can stop the whole app in the background
    /// (every signal waits for StikDebug / StosDebug, which iOS may suspend): the PiP window and the way back freeze.
    /// Only record it here. An in-process detach trap would stop every thread while the enabler may be suspended.
    /// Normal QEMU preparation ends the attach in the debugger's script.
    private func noteLeaving() {
        guard debuggerAttached else { return }
        let start = VirtualMachineService.shared.startInFlight
        let script = ownScriptAttached ? "Cityiscoding's script" : adoptedScript ? "a script with Cityiscoding's handler" : "an unknown script"
        log("leaving the app with a debugger attached (\(script)\(start ? ", VM start in flight" : ""))", level: "warning")
        AppDiagnosticLog.shared.remember("left the app with a debugger attached (\(script))")
    }

    /// After QEMU started under Cityiscoding's script: the script must be gone once QEMU's code buffer is prepared.
    /// A delayed check is diagnostic only: never execute a process-stopping trap from a timer.
    public func confirmDetachedAfterQEMU() {
        guard usesScript, state != .entitled else { return }
        Task { @MainActor in
            let gone = await self.waitUntil(seconds: 8) { !self.debuggerAttached }
            self.noteDebuggerState()
            if gone { return }
            let script = self.ownScriptAttached ? "Cityiscoding's script" : self.adoptedScript ? "a script with Cityiscoding's handler" : "an unknown script"
            self.log("debugger still attached 8 s after QEMU started (\(script))", level: "warning")
        }
    }

    /// The enabler's URL for a JIT launch (no pid): StikDebug `debugApp(withBundleID:)`, StosDebug's bundle branch.
    /// Both start a new, suspended process and attach before it runs, then run the script. No report address: the
    /// new process has its own.
    private func launchURL(for target: Enabler, forVMStart: Bool) -> URL? {
        let script = Self.relaunchScriptData(forVMStart: forVMStart)
        switch target {
        case .stosDebug:
            var query = [("bundleId", bundleID), ("appName", AppBrand.name)]
            if usesScript { query.append(("script", script)) }
            return Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
        case .stikDebug, .automatic:
            var query = [("bundle-id", bundleID)]
            if usesScript { query.append(("script-data", script)) }
            return Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
        }
    }

    /// Opens the enabler for a JIT launch and ends this process once iOS has handed the URL over. Returns false when
    /// no enabler is installed. `forVMStart`: the script stays attached for QEMU, and the new process starts the VM.
    @discardableResult
    private func launchWithJIT(forVMStart: Bool, reason: String) -> Bool {
        // The new process starts the primary VM by itself (openInitialVM), so on TXM its script stays for QEMU
        // whenever there is a VM to start; otherwise that start would find no debugger and ask for another launch.
        let forVMStart = forVMStart || (usesScript && AlpineRuntimeService.shared.usesVM
            && VirtualMachineService.shared.primary?.installed == true)
        guard let target = activeEnabler, let url = launchURL(for: target, forVMStart: forVMStart) else {
            enabler = ""
            return false
        }
        // Already on its way out for an earlier request: one launch is enough.
        if launchRequested { return true }
        launchRequested = true
        attempts += 1
        enabler = target.title
        lastRequestAt = Date()
        requestAnswered = false
        let intent = LaunchIntent(at: Date(), forVMStart: forVMStart, enabler: target.title)
        if let data = try? JSONEncoder().encode(intent) {
            UserDefaults.standard.set(data, forKey: Self.launchIntentKey)
        }
        if forVMStart, VMOpenRequest.load() == nil, let resume = resumeAfterRelaunch { resume.save() }
        AlpineTerminalManager.shared.persistSessions()
        UserDefaults.standard.synchronize()
        log("asking \(target.title) to launch Cityiscoding with JIT" + (forVMStart ? " and its script for a VM start" : " (attach and detach)") + ": \(reason)")
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            Task { @MainActor in
                guard let self else { return }
                guard opened else {
                    self.launchRequested = false
                    UserDefaults.standard.removeObject(forKey: Self.launchIntentKey)
                    self.log("iOS did not open \(target.title)", level: "warning")
                    self.detail = "Không mở được \(target.title). Mở \(target.title) một lần, kiểm tra VPN / pairing rồi thử lại."
                    return
                }
                // The enabler launches a new process; this one goes first, so nothing ever attaches to it. A save that
                // hangs must not keep it: the exit comes after 4 s at the latest.
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { Self.endProcess(for: target.title) }
                _ = await AlpinePersistenceService.shared.saveNow(reason: "jit-launch")
                try? await Task.sleep(nanoseconds: 700_000_000)
                Self.endProcess(for: target.title)
            }
        }
        return true
    }

    private static var ending = false

    /// Ends this process for a JIT launch (once), with the session closed so the next launch does not report it as
    /// incomplete.
    private static func endProcess(for enabler: String) {
        guard !ending else { return }
        ending = true
        AppDiagnosticLog.shared.record("app", "ending this process: \(enabler) launches Cityiscoding with JIT")
        AppDiagnosticLog.shared.endSession()
        AppDiagnosticLog.shared.flush()
        UserDefaults.standard.synchronize()
        // `_exit`, not `exit`: the loaded QEMU libraries register exit handlers that are not safe to run from here.
        _exit(0)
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

    /// When Cityiscoding last asked StikDebug / StosDebug to attach with its script for a VM start (this process).
    private var scriptRequestedAt: Date?
    private var lastRequestAt: Date?
    /// The last request was answered (the debugger attached at launch, or the script reported and detached): returning
    /// to the app after that is not "back from the enabler". Until 8.7.1 every return within 10 min of a JIT launch was
    /// logged as "back in Cityiscoding … no debugger attached" (Debug.txt 2026-12-07 11:35).
    private var requestAnswered = false
    /// The debugger attached now is the first one seen while a VM start of this process waited for its own request:
    /// the script that request carried (StikDebug and StosDebug run the script a request brings instead of one of
    /// their own). Cleared when that debugger goes, or when the script's report shows it went.
    private var attachFollowsRequest = false
    /// How long a VM start waits for StikDebug / StosDebug to attach after asking.
    private static let scriptAttachWait: Double = 180
    /// How long an attach still counts as the one a VM-start request brought. Past `scriptAttachWait` the start has
    /// given up, and Cityiscoding's script is let go as soon as it is seen (`noteDebuggerState`).
    private static let scriptAttachWindow: Double = 600
    /// universal.js (attached by StikDebug / StosDebug on its own) accepted Cityiscoding's handler during this attach.
    private var adoptedScript = false
    private var releasing = false
    /// Whether `refresh()` last saw a debugger attached (its changes are logged).
    private var sawDebugger = false

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("jit", text, level: level)
    }

    /// Cityiscoding's own script is attached right now: the first attach seen while a VM start waited for its own
    /// request (`scriptAttachWindow`). Nothing is written into the app to prove it: the app stays stopped from the
    /// script's `vAttach` until its first `c`, and 8.6.0-8.6.1's marker write in that window is the leading suspect
    /// for the black screen after a request (StikDebugJITScript). Any other attached debugger may run a script that answers QEMU's `brk #0x69` with an error
    /// (StikDebug's universal.js) or not at all, and is asked which script it runs (`attachedScriptServesQEMU`).
    public var ownScriptAttached: Bool {
        attachFollowsRequest && debuggerAttached
    }

    /// A VM-start request of this process has not been answered by an attach yet (`scriptAttachWindow`).
    private var scriptRequestOpen: Bool {
        scriptRequestedAt.map { Date().timeIntervalSince($0) < Self.scriptAttachWindow } ?? false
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

    /// The script for a request from this process: it serves QEMU for a VM start, otherwise it attaches and detaches.
    private func scriptData(forVMStart: Bool) -> String {
        StikDebugJITScript.base64(mode: forVMStart ? .serveQEMU : .attachOnly,
                                  reportAddress: a3012_jit_report_address(), pid: getpid())
    }

    /// StikDebug (StikJIT INTEGRATION.md): stikdebug://enable-jit?bundle-id=<id>&pid=<pid>[&script-data=<base64>].
    /// With a pid, StikDebug brings Cityiscoding back on screen right before it runs the script.
    private func stikDebugURL(forVMStart: Bool) -> URL? {
        var query = [("bundle-id", bundleID), ("pid", String(getpid()))]
        if usesScript { query.append(("script-data", scriptData(forVMStart: forVMStart))) }
        return Self.url(scheme: "stikdebug", host: "enable-jit", query: query)
    }

    /// StosDebug (stossy11/StosDebug, URLScheme.swift `EnableJIT`):
    /// stosdebug://enableJIT?bundleId=<id>&appName=<name>&pid=<pid>&relaunchApp=false[&script=<base64>].
    /// `relaunchApp=false` keeps this process (StosDebug would otherwise relaunch Cityiscoding); StosDebug runs the script
    /// only where it detects TXM, like StikDebug.
    private func stosDebugURL(forVMStart: Bool) -> URL? {
        var query = [("bundleId", bundleID), ("appName", AppBrand.name), ("pid", String(getpid())), ("relaunchApp", "false")]
        if usesScript { query.append(("script", scriptData(forVMStart: forVMStart))) }
        return Self.url(scheme: "stosdebug", host: "enableJIT", query: query)
    }

    /// The script for the relaunched process: no report (another process, another address). For a VM start the new
    /// process finds it attached without having asked and asks it through `brk #0xf00d` (x16 = 2), which this script
    /// answers; otherwise it attaches and detaches.
    private static func relaunchScriptData(forVMStart: Bool) -> String {
        StikDebugJITScript.base64(mode: forVMStart ? .serveQEMU : .attachOnly, reportAddress: 0, pid: 0)
    }

    /// Starts Cityiscoding again with JIT. `forVMStart`: the new process starts a VM at once (a running no-JIT VM
    /// moves to the JIT engine), so the script stays attached for QEMU; otherwise (an extension patch) it attaches
    /// and detaches. StosDebug relaunches the app itself (`relaunchApp=true`); StikDebug launches it by bundle id once
    /// this process has ended. Without an enabler (TrollStore JIT) the app just closes and the user opens it again.
    public func relaunchWithJIT(forVMStart: Bool = true) {
        if launchWithJIT(forVMStart: forVMStart, reason: "relaunch") { return }
        log("relaunch with JIT: no enabler installed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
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
    ///   prepares that region may be attached then: Cityiscoding's own, or a universal.js that took Cityiscoding's
    ///   handler. StikDebug's universal.js on its own (2026-03-29) answers 0x69 with 0xE0000069 and leaves the region
    ///   unprepared, so QEMU's translated code cannot run, and under it a Swift trap freezes the app (it never steps
    ///   over a `brk` it does not know). Until 8.5.0 any debugger attached after any earlier request was taken for
    ///   Cityiscoding's script, with no time limit (a process StikDebug launched with universal.js, then a request,
    ///   counted as Cityiscoding's script). Now only the first attach seen while this start waits for its own request
    ///   is (`ownScriptAttached`); a debugger found attached otherwise is asked which script it runs.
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
            // This process is the launch an earlier request asked for, and nothing attached: asking again would only
            // relaunch it once more. The caller runs the VM without JIT (automatic mode) or shows this.
            if launchedForJIT, !launchRetryAllowed {
                launchRetryAllowed = true
                return "\(enabler.isEmpty ? "StikDebug" : enabler) đã mở lại Cityiscoding nhưng không gắn debugger (VPN / pairing chưa sẵn sàng, hoặc yêu cầu bị từ chối). Lần này máy ảo không dùng JIT; khởi động lại máy ảo để thử lại."
            }
            let pending = scriptRequestedAt.map { Date().timeIntervalSince($0) < 60 } ?? false
            if !pending {
                // Seen on iOS 26.2 with StikDebug 3.2.2: it attaches in ~3 s with airplane mode on, and fails with a
                // Connection Error on 5G; the hint has to be on screen before the app leaves.
                status("Đang mở \(activeEnabler?.title ?? "StikDebug") để mở lại Cityiscoding với JIT. Cần LocalDevVPN bật; trên 4G/5G hãy bật chế độ máy bay trước, tắt lại khi máy ảo đã chạy…")
                guard requestEnable(forVMStart: true) else {
                    return "Không thấy StikDebug hay StosDebug. Trên iOS 26 cần một trong hai (mã nguồn mở) để bật JIT cho máy ảo."
                }
                // This process ends in a moment; the enabler launches Cityiscoding again, which starts this VM.
                status("\(enabler.isEmpty ? "StikDebug" : enabler) sẽ mở lại Cityiscoding với JIT; máy ảo tự khởi động sau đó.")
            } else {
                status("Chờ \(enabler.isEmpty ? "StikDebug" : enabler) gắn vào Cityiscoding…")
            }
            guard await waitUntil(seconds: Self.scriptAttachWait, { self.debuggerAttached }) else {
                // The request stays open: if the script attaches later, it is known as Cityiscoding's and let go.
                log("no debugger attached within 3 min", level: "warning")
                return "\(enabler.isEmpty ? "StikDebug" : enabler) chưa gắn vào Cityiscoding sau 3 phút. Kiểm tra file pairing, VPN (LocalDevVPN) rồi thử lại."
            }
            // Seen while this start's request is open: the attach is the script it carried (noteDebuggerState).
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
        noteDebuggerState()
        if ownScriptAttached {
            log("Cityiscoding's script is attached (it came with this start's request)")
            return nil
        }
        if adoptedScript { return nil }
        log("a debugger is attached but this process did not send its script (opened from StikDebug / StosDebug, or relaunched): asking the attached script to take QEMU's handler")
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
        case .detached:
            log("the debugger detached before Cityiscoding's call", level: "warning")
            refresh()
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

    /// Logs a debugger that came or went since the last look. The first one after a VM-start request of this process
    /// is the script that request carried.
    ///
    /// Nothing asks the script to detach on a timer (8.6.1 did after 60 s): that call is a `brk`, which stops the whole
    /// app until the enabler answers, and by then StikDebug / StosDebug have been in the background long enough for
    /// iOS to suspend them. A VM start ends the attach at QEMU's `brk #0x69`, a start that stops before it releases the
    /// script at once (VirtualMachineService), and a request without a VM start leaves no script attached
    /// (`StikDebugJITScript.Mode.attachOnly`).
    private func noteDebuggerState() {
        // A report means Cityiscoding's script detached since the last look, even if a debugger is attached again.
        collectScriptReport()
        let attached = debuggerAttached
        guard attached != sawDebugger else { return }
        sawDebugger = attached
        if attached {
            // Set by a VM-start request, used up by the first attach after it.
            if scriptRequestOpen {
                attachFollowsRequest = true
                scriptRequestedAt = nil
            }
            let after = lastRequestAt.map { ", \(AppHealthMonitor.duration(Date().timeIntervalSince($0))) after asking" } ?? ""
            log("debugger attached" + (ownScriptAttached ? " (Cityiscoding's script for a VM start)" : "") + after)
            // The start that asked is over (it waits `scriptAttachWait`): the script would wait for a QEMU that never
            // comes, and the app would stop at every signal until it went.
            // A launch for a VM start is attached before the app runs: its start comes a moment later (launchGrace).
            let inLaunchGrace = launchGraceUntil.map { Date() < $0 } ?? false
            if attachFollowsRequest, !inLaunchGrace, !VirtualMachineService.shared.startInFlight {
                releaseDebuggerIfUnneeded(reason: "the VM start that asked for it is over")
            }
        } else {
            attachFollowsRequest = false
            log("debugger detached")
        }
    }

    /// Logs the report Cityiscoding's script left when it detached (once per detach). The script writes it right before
    /// its `D`, so the attach it belonged to is over: a debugger attached by now is another one.
    func collectScriptReport() {
        let raw = a3012_jit_report_take()
        guard raw != 0 else { return }
        attachFollowsRequest = false
        requestAnswered = true
        if sawDebugger {
            sawDebugger = false
            log("debugger detached")
        }
        guard let report = StikDebugJITScript.Report(raw: raw) else {
            log(String(format: "unreadable report from the JIT script: 0x%016llx", raw), level: "warning")
            return
        }
        log(report.summary, level: report.expected ? "info" : "warning")
    }

    /// Back in Cityiscoding (willEnterForeground) soon after a request, or with a debugger attached: logs how far the
    /// attach got. A Debug.txt that ends right after this line shows the app was stopped from here on.
    private func noteReturn() {
        noteDebuggerState()
        let attached = debuggerAttached
        let sinceRequest = lastRequestAt.map { Date().timeIntervalSince($0) }
        guard attached || (!requestAnswered && (sinceRequest ?? .infinity) < 600) else { return }
        let after = sinceRequest.map { " \(AppHealthMonitor.duration($0)) after asking \(enabler.isEmpty ? "the JIT enabler" : enabler)" } ?? ""
        let state: String
        if !attached {
            state = "no debugger attached"
        } else {
            state = ownScriptAttached ? "Cityiscoding's script attached" : "a debugger attached"
        }
        log("back in Cityiscoding\(after): \(state)")
        // On disk before anything else runs: if the app stops for good from here on, Debug.txt and the next launch's
        // "previous session" line still show it came back.
        AppDiagnosticLog.shared.remember("back from \(enabler.isEmpty ? "the JIT enabler" : enabler) (\(state))")
        AppDiagnosticLog.shared.flush()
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

    /// The "turn JIT on" buttons of the VM screens; not limited by the automatic-attempt counter. On iOS 26 (TXM) a VM
    /// start asks again by itself with the script that serves QEMU, so this request only attaches and detaches.
    public func requestForVirtualMachine() {
        refresh()
        if isEnabled { return }
        // TXM: the launch this causes starts the VM by itself, so its script stays for QEMU.
        let vmWaits = usesScript && VirtualMachineService.shared.primary?.installed == true
        if !requestEnable(forVMStart: vmWaits) {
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

    /// Opens StikDebug / StosDebug. `forVMStart` (iOS 26, TXM): a VM start waits for the script to serve QEMU's
    /// `brk #0x69`; without one the script attaches and detaches at once, so no debugger stays attached for nothing.
    @discardableResult
    public func requestEnable(forVMStart: Bool = false) -> Bool {
        // Seen detached now, so the attach this request brings is noticed.
        noteDebuggerState()
        // A VM start still waits for the attach its own request brings: a button pressed meanwhile must not swap in
        // a script that detaches at once, so it asks again for the one that serves QEMU.
        let servesQEMU = usesScript && (forVMStart || (scriptRequestOpen && VirtualMachineService.shared.startInFlight))
        // iOS 26 (TXM): never attach to this running process; the enabler launches Cityiscoding anew (UTM's model).
        if usesScript {
            return launchWithJIT(forVMStart: servesQEMU, reason: servesQEMU ? "VM start" : "JIT button")
        }
        let target = activeEnabler
        guard let target, let url = (target == .stosDebug ? stosDebugURL(forVMStart: servesQEMU) : stikDebugURL(forVMStart: servesQEMU)) else {
            enabler = ""
            return false
        }
        attempts += 1
        enabler = target.title
        // Only a VM-start request leaves a script attached that the next attach is taken for.
        scriptRequestedAt = servesQEMU ? Date() : nil
        lastRequestAt = Date()
        requestAnswered = false
        let script = !usesScript ? "" : servesQEMU ? " with Cityiscoding's script for a VM start" : " and detach at once (no VM start waiting)"
        log("asking \(target.title) to attach" + script)
        UIApplication.shared.open(url)
        // StikDebug attaches while Cityiscoding is in the background; re-check shortly after returning.
        for delay in [2.0, 5.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refresh() }
        }
        return true
    }

    public func refresh() {
        noteDebuggerState()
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
                ? "JIT đang bật: debugger đã gắn, script đã sẵn sàng cho QEMU."
                : "JIT đang bật (có debugger/JIT enabler gắn vào)."
        } else if Self.probeMapJIT() {
            state = .entitled
            detail = "JIT khả dụng nhờ entitlement (TrollStore)."
        } else {
            state = .unavailable
            if usesScript {
                detail = "JIT chưa bật lúc này: sẽ được bật khi bạn khởi động máy ảo."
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
