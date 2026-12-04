import Foundation
import UIKit

/// Where a launch's time goes, written to Debug.txt once per launch: the time before Cityiscoding's own code runs
/// (iOS, dyld), the services and views built for the first screen, and until the app is active. Initializers that
/// took long are named. Main thread only.
enum LaunchTiming {
    private static var appInitAt: Date?
    private static var firstScreenAt: Date?
    private static var slowSteps: [String] = []
    private static var reported = false

    private static var activeObserver: NSObjectProtocol?

    /// First line of `CityiscodingApp.init`.
    static func appInitStarted() {
        guard appInitAt == nil else { return }
        appInitAt = Date()
        // The scene phase may already be active when the root view starts observing it: the app's own
        // notification is the reliable first "active".
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { _ in
            Task { @MainActor in
                becameActive(debuggerAttached: JITStatusService.shared.debuggerAttached)
                if reported, let observer = activeObserver {
                    NotificationCenter.default.removeObserver(observer)
                    activeObserver = nil
                }
            }
        }
    }

    /// Notes a launch-time initializer (or other step) that took 50 ms or more.
    static func step(_ name: String, since start: Date) {
        guard !reported else { return }
        let seconds = Date().timeIntervalSince(start)
        guard seconds >= 0.05 else { return }
        slowSteps.append("\(name) \(format(seconds))")
    }

    /// The root view appeared (its views and the services they own are built).
    static func firstScreenAppeared() {
        guard firstScreenAt == nil else { return }
        firstScreenAt = Date()
    }

    /// The scene became active for the first time: writes the launch line.
    static func becameActive(debuggerAttached: Bool) {
        guard !reported, let appInitAt else { return }
        reported = true
        let now = Date()
        var parts: [String] = []
        var total = now.timeIntervalSince(appInitAt)
        if let started = processStartDate() {
            let before = appInitAt.timeIntervalSince(started)
            if before >= 0, before < 600 {
                parts.append("before app code \(format(before))")
                total += before
            }
        }
        if let firstScreenAt {
            parts.append("app code → first screen built \(format(firstScreenAt.timeIntervalSince(appInitAt)))")
        }
        parts.append("→ active \(format(now.timeIntervalSince(appInitAt)))")
        if !slowSteps.isEmpty { parts.append("slow: " + slowSteps.joined(separator: ", ")) }
        if debuggerAttached { parts.append("debugger attached at launch") }
        AppDiagnosticLog.shared.record("app", "launch timing: " + parts.joined(separator: "; "),
                                       level: total >= 4 ? "warning" : "info")
        slowSteps.removeAll()
    }

    /// Returns once the app is active (at once after the first time), or after `timeout` seconds.
    @MainActor
    static func untilActive(timeout: Double = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !reported, UIApplication.shared.applicationState != .active, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func format(_ seconds: TimeInterval) -> String {
        String(format: "%.2f s", seconds)
    }

    /// When iOS started this process (kinfo_proc p_starttime).
    private static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
