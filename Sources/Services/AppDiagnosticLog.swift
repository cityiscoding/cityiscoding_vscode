import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A private file sink. Callers must supply generic diagnostics, never program output.
final class AppDiagnosticLog {
    static let shared = AppDiagnosticLog()
    private let queue = DispatchQueue(label: "app.diagnostic.file")
    private let limit = 2 * 1024 * 1024
    private let session = UUID().uuidString
    private var started = false
    private var directory: URL {
        #if DIAGNOSTIC_TESTING
        if let path = ProcessInfo.processInfo.environment["DIAGNOSTIC_TEST_DIRECTORY"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
    }
    private var current: URL { directory.appendingPathComponent("Debug.txt") }
    private var previous: URL { directory.appendingPathComponent("Debug.previous.txt") }
    private let marker = "AppDiagnosticLog.sessionActive"

    func start() {
        ProcessDiagnosticCapture.shared.install()
        queue.sync {
            guard !started else { return }
            started = true
            let incomplete = UserDefaults.standard.bool(forKey: marker)
            UserDefaults.standard.set(true, forKey: marker)
            write("session", incomplete ? "session started; previous session incomplete" : "session started", "info")
            let process = ProcessInfo.processInfo
            write("session", "OS \(process.operatingSystemVersion.majorVersion).\(process.operatingSystemVersion.minorVersion).\(process.operatingSystemVersion.patchVersion); memory \(process.physicalMemory / 1048576) MiB", "info")
        }
    }

    func record(_ component: String, _ message: String, level: String = "info") {
        queue.async { [self] in
            guard started else { return }
            write(component, message, level)
        }
        if level.lowercased() == "error" { flush() }
    }

    func flush() {
        queue.sync {
            guard let handle = try? FileHandle(forWritingTo: current) else { return }
            try? handle.synchronize()
            try? handle.close()
        }
    }

    func endSession() {
        queue.sync {
            guard started else { return }
            write("session", "session ended", "info")
            UserDefaults.standard.set(false, forKey: marker)
            started = false
        }
    }

    // Conservative fail-closed filtering: potentially sensitive or multiline input is discarded whole.
    private func safe(_ text: String) -> String {
        guard text.utf8.count <= 1024, !text.contains("\n"), !text.contains("\r") else { return "[redacted]" }
        let pattern = #"(?i)(https?://|[a-z][a-z0-9+.-]*://|(?:^|[\s=:"'])/(?:[^\s/]+/)*[^\s]+|[A-Za-z]:\\|\b(?:authorization|cookie|password|passwd|secret|token|api[_-]?key|credential|bearer|private[_-]?key|pin)\b|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|[A-Za-z0-9_-]{32,})"#
        guard text.range(of: pattern, options: .regularExpression) == nil else { return "[redacted]" }
        return text
    }

    private func write(_ component: String, _ message: String, _ level: String) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) [\(safe(level))] [\(safe(component))] build=\(safe(build)) session=\(session) \(safe(message))\n"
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
                while offset < count {
                    let n = buffer.withUnsafeBytes { write(original, $0.baseAddress!.advanced(by: offset), count - offset) }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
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
