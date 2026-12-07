import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(iOS)
import os
#endif

/// The app's own log, Documents/Debug.txt (2 MiB, then rolled over to Debug.previous.txt), for reading what happened
/// on a device. Every message is scrubbed before it reaches the file: an address keeps only its scheme and host, a
/// file path its last component, and credentials, e-mail addresses and long token-like runs become [redacted];
/// multiline text is joined with " ⏎ ", control characters and terminal escapes are dropped, long text is cut.
/// A line repeated back to back within a minute is written once, followed by how many times it came again.
final class AppDiagnosticLog {
    static let shared = AppDiagnosticLog()
    private let queue = DispatchQueue(label: "app.diagnostic.file")
    private let limit = 2 * 1024 * 1024
    /// Short to read, long enough to tell the sessions of one file apart.
    private let session = String(UUID().uuidString.prefix(8))
    private let build = AppDiagnosticLog.word(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")
    private var started = false
    private var lastKey = ""
    private var lastKeyDate = Date.distantPast
    private var repeats = 0
    /// Used on `queue` only.
    private let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var directory: URL {
        #if DIAGNOSTIC_TESTING
        if let path = ProcessInfo.processInfo.environment["DIAGNOSTIC_TEST_DIRECTORY"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
    }
    private var current: URL { directory.appendingPathComponent("Debug.txt") }
    private var previous: URL { directory.appendingPathComponent("Debug.previous.txt") }
    /// Until 8.6.9 these two lived in UserDefaults and were written on the log queue. A UserDefaults write posts
    /// NSUserDefaultsDidChangeNotification on the writing thread, and SwiftUI's @AppStorage observer then waits for
    /// SwiftUI's update lock; the main thread held that lock while it waited for the log queue (`flush()` in the
    /// scenePhase onChange on leaving the screen). Deadlock: the app froze in the background, PiP stopped updating,
    /// the log went silent, and iOS ended it on the way back (0x8BADF00D scene-update, crash reports of 2026-12-06).
    /// Now they are a small file next to the log, and the log queue never touches UserDefaults.
    private let legacyMarker = "AppDiagnosticLog.sessionActive"
    private let legacyLastSeenKey = "AppDiagnosticLog.lastSeen"
    private var stateFile: URL { directory.appendingPathComponent("Debug.state") }

    /// "active" or "ended" on the first line, what the app last did on the second. Log queue only.
    private func readState() -> (active: Bool, lastSeen: String?)? {
        guard let text = try? String(contentsOf: stateFile, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let seen = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (lines.first == "active", seen.isEmpty ? nil : seen)
    }

    private func writeState(active: Bool, lastSeen: String?) {
        let text = (active ? "active" : "ended") + "\n" + (lastSeen ?? "") + "\n"
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: stateFile, options: .atomic)
    }

    private var lastSeen: String?

    func start() {
        ProcessDiagnosticCapture.shared.install()
        queue.sync {
            guard !started else { return }
            started = true
            // Read only: the first launch of 8.7 takes over the state an older build left in UserDefaults.
            let saved = readState() ?? (UserDefaults.standard.bool(forKey: legacyMarker),
                                        UserDefaults.standard.string(forKey: legacyLastSeenKey))
            var opening = "session started"
            if saved.active {
                // iOS ends a suspended app, or one over its memory limit, without a last line: what it last saw.
                opening += "; previous session incomplete"
                if let seen = saved.lastSeen, !seen.isEmpty { opening += " (last seen \(seen))" }
            }
            let now = Date()
            // Replaced as the app runs; a session that ends while starting up says so.
            lastSeen = stamp.string(from: now) + " starting up"
            writeState(active: true, lastSeen: lastSeen)
            write("session", opening, "info", at: now)
            write("session", Self.deviceSummary(), "info", at: now)
        }
    }

    func record(_ component: String, _ message: String, level: String = "info") {
        let now = Date()
        queue.async { [self] in
            guard started else { return }
            let key = level + "\u{1}" + component + "\u{1}" + message
            if key == lastKey, now.timeIntervalSince(lastKeyDate) < 60 {
                repeats += 1
                lastKeyDate = now
                return
            }
            writeRepeats()
            lastKey = key
            lastKeyDate = now
            write(component, message, level, at: now)
        }
        // An error is in the file before the caller goes on (a crash may follow).
        if level.lowercased() == "error" { queue.sync {} }
    }

    /// Writes what is pending (the count of a repeated line) and syncs the file: on leaving the screen and on exit.
    /// `wait: false` from SwiftUI / UIKit callbacks on the main thread: the main thread then never waits for the log
    /// queue while it holds SwiftUI's update lock.
    func flush(wait: Bool = true) {
        let work = { [self] in
            writeRepeats()
            guard let handle = try? FileHandle(forWritingTo: current) else { return }
            try? handle.synchronize()
            try? handle.close()
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    func endSession() {
        queue.sync {
            guard started else { return }
            writeRepeats()
            write("session", "session ended", "info", at: Date())
            lastSeen = nil
            writeState(active: false, lastSeen: nil)
            started = false
        }
    }

    /// Kept for the first line of the next launch: what the app was doing when it was last heard from.
    func remember(_ state: String) {
        let now = Date()
        queue.async { [self] in
            guard started else { return }
            lastSeen = stamp.string(from: now) + " " + state
            writeState(active: true, lastSeen: lastSeen)
        }
    }

    private func writeRepeats() {
        guard repeats > 0 else { return }
        let count = repeats
        repeats = 0
        write("log", "the line above came \(count) more time\(count == 1 ? "" : "s"), the last at \(stamp.string(from: lastKeyDate))",
              "info", at: lastKeyDate)
    }

    private func write(_ component: String, _ message: String, _ level: String, at date: Date) {
        let line = "\(stamp.string(from: date)) [\(Self.word(level))] [\(Self.word(component))] build=\(build) session=\(session) \(Self.scrub(message))\n"
        guard let data = line.data(using: .utf8), data.count <= limit else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let size = (try? fm.attributesOfItem(atPath: current.path)[.size] as? NSNumber)?.intValue ?? 0
            if size + data.count > limit {
                if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                if fm.fileExists(atPath: current.path) { try fm.moveItem(at: current, to: previous) }
            }
            if !fm.fileExists(atPath: current.path) { _ = fm.createFile(atPath: current.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch { /* File errors must not recurse into process capture. */ }
    }

    // MARK: - Scrubbing

    /// Level, component and build: one short plain word.
    static func word(_ text: String) -> String {
        let kept = String(text.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }.prefix(32))
        return kept.isEmpty ? "-" : kept
    }

    /// In order: terminal escapes and control characters; addresses (credentials, port, path and query dropped);
    /// HTTP credentials; `key: value` / `key=value` secrets; well-known token shapes; e-mail addresses; absolute
    /// paths (to their last component); and any run of 32 or more letters, digits, '-' or '_'.
    private static let rules: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            (#"\u001B\[[0-9;?]*[ -/]*[@-~]|\u001B\][^\u0007\u001B]*(?:\u0007|\u001B\\)?"#, ""),
            (#"[\u0000-\u001F\u007F]"#, " "),
            (#"(?i)\b([a-z][a-z0-9+.-]{1,15})://(?:[^\s/?#@]*@)?([^\s/?#:@]*)(?::\d+)?(?:[/?#]\S*)?"#, "$1://$2"),
            (#"(?i)\b(bearer)\s+[^\s,;]+"#, "$1 [redacted]"),
            (#"\b(Basic)\s+[A-Za-z0-9+/]{8,}={0,2}"#, "$1 [redacted]"),
            (#"(?i)\b(authorization|proxy-authorization|cookie|set-cookie|password|passwd|pwd|passphrase|secret|client[_-]?secret|token|access[_-]?token|refresh[_-]?token|id[_-]?token|auth[_-]?token|api[_-]?key|apikey|x-api-key|credentials?|private[_-]?key|session[_-]?(?:id|key|token)|pin|otp)\b(["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,;&]+)"#,
             "$1$2[redacted]"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{16,}|sk-[A-Za-z0-9_-]{16,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,})"#,
             "[redacted]"),
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[redacted]"),
            (#"(?<![\w.~-])/(?:[^\s/:"'<>|]+/)+([^\s/:"'<>|]+)"#, "…/$1"),
            (#"[A-Za-z0-9_-]{32,}"#, "[redacted]"),
        ]
        return patterns.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    static func scrub(_ message: String) -> String {
        var text = message
        if text.count > 16_000 {
            // The tail of a cut word could be the readable part of a secret.
            text = String(text.prefix(16_000))
            if let space = text.lastIndex(where: { $0 == " " || $0.isNewline }) { text = String(text[..<space]) }
        }
        if text.contains(where: { $0.isNewline }) {
            text = text.split(whereSeparator: { $0.isNewline })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ⏎ ")
        }
        for (rule, template) in rules {
            text = rule.stringByReplacingMatches(in: text, options: [], range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        if text.count > 1_000 { text = String(text.prefix(1_000)) + " …(+\(text.count - 1_000))" }
        return text
    }

    // MARK: - Device and memory

    static func deviceSummary() -> String {
        let process = ProcessInfo.processInfo
        let system = process.operatingSystemVersion
        var parts: [String] = []
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { parts.append("app \(word(version))") }
        parts.append("OS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
        var name = utsname()
        if uname(&name) == 0 {
            // "iPhone15,2": the model.
            let machine = withUnsafeBytes(of: &name.machine) { raw in String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self) }
                .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "," || $0 == "_" || $0 == "-") }
            if !machine.isEmpty { parts.append("device \(machine.prefix(32))") }
        }
        parts.append("memory \(process.physicalMemory / 1_048_576) MiB")
        parts.append("cores \(process.activeProcessorCount)")
        #if os(iOS)
        if process.isLowPowerModeEnabled { parts.append("low power mode") }
        parts.append("thermal \(thermalName(process.thermalState))")
        #endif
        if let memory = memory() { parts.append(describe(memory)) }
        return parts.joined(separator: "; ")
    }

    #if os(iOS)
    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    #endif

    struct Memory {
        let footprint: Int
        let available: Int
    }

    /// What iOS judges the app by when memory runs short: its physical footprint and what it may still allocate,
    /// in MiB. Nil where it cannot be read.
    static func memory() -> Memory? {
        #if os(iOS)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Memory(footprint: Int(info.phys_footprint / 1_048_576), available: Int(os_proc_available_memory() / 1_048_576))
        #else
        return nil
        #endif
    }

    static func describe(_ memory: Memory) -> String {
        "footprint \(memory.footprint) MiB, available \(memory.available) MiB"
    }

    /// "; footprint 812 MiB, available 1830 MiB", or "" where memory cannot be read.
    static func memoryText() -> String {
        memory().map { "; " + describe($0) } ?? ""
    }
}

/// Watches the running app from a utility queue: a main thread that does not answer for two seconds while the app
/// is on screen (logged when the hang starts and when it ends), memory that moved by 128 MiB or runs low (sampled
/// every 30 s, also in the background, where iOS ends apps for memory first), thermal state, and the moves between
/// foreground and background, each with the memory at that moment.
final class AppHealthMonitor {
    static let shared = AppHealthMonitor()
    private let queue = DispatchQueue(label: "app.diagnostic.health", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var foreground = true
    private var phaseSince = Date()
    private var generation = 0
    private var waiting = false
    private var sentAt = DispatchTime.now()
    private var hangReported = false
    private var ticks = 0
    private var loggedFootprint = -1
    private var lastMemoryLog = Date.distantPast
    /// Wall clock of the last tick: a jump means the whole process did not run (iOS suspended or stopped it).
    private var lastTickWall = Date()
    /// Reads the main thread's stack (the C bridge on the device; nil in tests).
    var mainStack: (() -> String)?

    func start() {
        let first: Bool = queue.sync {
            guard timer == nil else { return false }
            let source = DispatchSource.makeTimerSource(queue: queue)
            // From early in the launch, so a main thread blocked while the first screen is built is reported too.
            source.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source
            source.resume()
            return true
        }
        guard first else { return }
        #if os(iOS)
        a3012_stack_note_main_thread()
        mainStack = {
            var buffer = [CChar](repeating: 0, count: 4096)
            let frames = a3012_stack_main(&buffer, buffer.count)
            return frames > 0 ? String(cString: buffer) : ""
        }
        _ = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in
            let state = ProcessInfo.processInfo.thermalState
            AppDiagnosticLog.shared.record("device", "thermal state \(AppDiagnosticLog.thermalName(state))",
                                           level: state == .serious || state == .critical ? "warning" : "info")
        }
        _ = NotificationCenter.default.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { _ in
            AppDiagnosticLog.shared.record("device", ProcessInfo.processInfo.isLowPowerModeEnabled ? "low power mode on" : "low power mode off")
        }
        #endif
    }

    /// The scene moved to the foreground (active) or the background; inactive moments in between are not logged.
    func sceneMoved(toForeground: Bool) {
        let now = Date()
        queue.sync {
            guard toForeground != foreground else { return }
            let stayed = Self.duration(now.timeIntervalSince(phaseSince))
            foreground = toForeground
            phaseSince = now
            // A ping sent before the move says nothing about a hang.
            generation &+= 1
            waiting = false
            hangReported = false
            let memory = AppDiagnosticLog.memoryText()
            AppDiagnosticLog.shared.record("app", toForeground ? "foreground after \(stayed) in background\(memory)"
                                                              : "background after \(stayed) on screen\(memory)")
            AppDiagnosticLog.shared.remember((toForeground ? "on screen" : "in background") + memory)
        }
    }

    private func tick() {
        ticks &+= 1
        let now = Date()
        let gap = now.timeIntervalSince(lastTickWall)
        lastTickWall = now
        if gap > 3 {
            // A ping sent before the gap says nothing about the main thread.
            generation &+= 1
            waiting = false
            hangReported = false
            let text = String(format: "process did not run for %.0f s (suspended or stopped), running again %@",
                              gap, foreground ? "on screen" : "in the background")
            AppDiagnosticLog.shared.record("app", text + AppDiagnosticLog.memoryText(), level: "warning")
            AppDiagnosticLog.shared.remember((foreground ? "on screen" : "in background") + ", resumed after \(Int(gap)) s")
        }
        // The main thread is checked on screen and in the background alike: until 8.6.8 only on screen, so a main
        // thread stuck on the way back (before the scene reported "active") left no trace in the log.
        do {
            if !waiting {
                waiting = true
                sentAt = .now()
                let sent = generation
                DispatchQueue.main.async { [self] in
                    queue.async { [self] in answered(sent) }
                }
            } else if !hangReported {
                let waited = Self.seconds(since: sentAt)
                if waited >= 2 {
                    hangReported = true
                    let place = foreground ? "on screen" : "in the background"
                    AppDiagnosticLog.shared.record("hang", String(format: "main thread blocked for %.1f s and counting (%@)", waited, place)
                                                   + AppDiagnosticLog.memoryText(), level: "warning")
                    // Where it is stuck, written to disk at once: iOS may end the app any moment now.
                    if let stack = mainStack?(), !stack.isEmpty {
                        AppDiagnosticLog.shared.record("hang", "main thread: " + stack, level: "warning")
                    }
                    AppDiagnosticLog.shared.remember(place + ", main thread blocked")
                    AppDiagnosticLog.shared.flush()
                }
            }
        }
        // About two seconds after launch, then every 30 s.
        if ticks % 60 == 1 { sampleMemory() }
    }

    private func answered(_ sent: Int) {
        guard sent == generation, waiting else { return }
        waiting = false
        if hangReported {
            hangReported = false
            AppDiagnosticLog.shared.record("hang", String(format: "main thread answered after %.1f s", Self.seconds(since: sentAt)), level: "warning")
            AppDiagnosticLog.shared.remember(foreground ? "on screen" : "in background")
        }
    }

    private func sampleMemory() {
        guard let memory = AppDiagnosticLog.memory() else { return }
        AppDiagnosticLog.shared.remember((foreground ? "on screen; " : "in background; ") + AppDiagnosticLog.describe(memory))
        // Every 60 s in the background, a line in the log itself: the last one before a gap shows when iOS stopped
        // (suspended, or ended) the process, which the freeze on the way back from PiP / the app switcher turns on.
        if !foreground, ticks % 120 == 1 {
            AppDiagnosticLog.shared.record("app", "still running in the background (" + Self.duration(Date().timeIntervalSince(phaseSince))
                                           + "); " + AppDiagnosticLog.describe(memory))
        }
        let low = memory.available < 300
        let moved = loggedFootprint < 0 || abs(memory.footprint - loggedFootprint) >= 128
        guard moved || (low && Date().timeIntervalSince(lastMemoryLog) >= 60) else { return }
        loggedFootprint = memory.footprint
        lastMemoryLog = Date()
        AppDiagnosticLog.shared.record("memory", AppDiagnosticLog.describe(memory) + (foreground ? "" : " (background)"),
                                       level: low ? "warning" : "info")
    }

    private static func seconds(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000_000
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min \(total % 60) s" }
        return "\(total / 3600) h \(total % 3600 / 60) min"
    }
}

/// Captures host descriptors while forwarding their bytes unchanged to the original descriptors.
final class ProcessDiagnosticCapture {
    static let shared = ProcessDiagnosticCapture()
    private let lock = NSLock()
    private let drainQueue = DispatchQueue(label: "app.diagnostic.capture")
    private var installed = false
    private var callback: ((String) -> Void)?
    private var stderrBytes = Data()
    private var stderrDrain: (() -> Void)?
    private var sources: [DispatchSourceRead] = []
    private let maxOutput = 64 * 1024
    var onStderrLine: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return callback }
        set { lock.lock(); callback = newValue; lock.unlock() }
    }
    func beginStderrRun() {
        drainQueue.sync { stderrDrain?(); lock.lock(); stderrBytes.removeAll(); lock.unlock() }
    }
    func stderrRunOutput() -> String {
        drainQueue.sync {
            stderrDrain?()
            lock.lock(); let copy = stderrBytes; lock.unlock()
            return String(decoding: copy, as: UTF8.self)
        }
    }
    func install() {
        drainQueue.sync {
            guard !installed else { return }
            installed = true
            setbuf(stdout, nil)
            capture(STDOUT_FILENO, stderr: false)
            capture(STDERR_FILENO, stderr: true)
        }
    }
    private func capture(_ target: Int32, stderr isStderr: Bool) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return }
        let original = dup(target)
        guard original >= 0 else { close(fds[0]); close(fds[1]); return }
        guard fcntl(fds[0], F_SETFL, O_NONBLOCK) >= 0, dup2(fds[1], target) >= 0 else {
            close(original); close(fds[0]); close(fds[1]); return
        }
        close(fds[1])
        // The original descriptor can be a pipe or terminal that a debugger opened when it launched the app
        // (StikDebug / StosDebug) and that nobody reads, or no longer exists. A blocking write there stopped this
        // queue, and once the capture pipe was full every thread that prints (the main thread too) stopped with it.
        // Copies to it are therefore non-blocking: dropped while it is full, given up once it fails.
        let originalFlags = fcntl(original, F_GETFL)
        if originalFlags >= 0 { _ = fcntl(original, F_SETFL, originalFlags | O_NONBLOCK) }
        #if canImport(Darwin)
        // Such a pipe whose reader is gone raises SIGPIPE. Ignored, it still stops the whole app while a JIT debugger
        // is attached (a traced process stops for every signal); EPIPE alone ends the forwarding just as well.
        _ = fcntl(original, F_SETNOSIGPIPE, 1)
        #endif
        var forwarding = true
        let readFD = fds[0]
        var line = [UInt8]()
        var discarded = false
        let drain = { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(readFD, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                var offset = 0
                while forwarding, offset < count {
                    let n = buffer.withUnsafeBytes { write(original, $0.baseAddress!.advanced(by: offset), count - offset) }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
                    if n <= 0 { forwarding = false; break }
                    offset += n
                }
                if isStderr {
                    lock.lock()
                    stderrBytes.append(contentsOf: buffer[0..<count])
                    if stderrBytes.count > maxOutput { stderrBytes.removeFirst(stderrBytes.count - maxOutput) }
                    lock.unlock()
                }
                for byte in buffer[0..<count] {
                    if byte == 10 {
                        if !discarded {
                            let value = String(decoding: line, as: UTF8.self)
                            if isStderr {
                                lock.lock(); let handler = callback; lock.unlock()
                                if let handler = handler { DispatchQueue.main.async { handler(value) } }
                            }
                            // Classify known failures; never persist the untrusted line itself.
                            let lower = value.lowercased()
                            if lower.contains("qemu") && (lower.contains("failed") || lower.contains("error")) {
                                AppDiagnosticLog.shared.record("host", "QEMU reported failure", level: "error")
                            } else if lower.contains("qemu") && lower.contains("warning") {
                                AppDiagnosticLog.shared.record("host", "QEMU reported warning", level: "warning")
                            }
                        }
                        line.removeAll(keepingCapacity: true); discarded = false
                    } else if !discarded {
                        if line.count < 4096 { line.append(byte) } else { line.removeAll(keepingCapacity: true); discarded = true }
                    }
                }
            }
        }
        if isStderr { stderrDrain = drain }
        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: drainQueue)
        source.setEventHandler(handler: drain)
        source.setCancelHandler { close(readFD); close(original) }
        sources.append(source)
        source.resume()
    }
}
