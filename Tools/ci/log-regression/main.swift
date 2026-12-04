import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        // stderr is captured by the log under test: say it on the original descriptor too.
        print("FAIL: " + message)
        exit(1)
    }
}

let documents = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DIAGNOSTIC_TEST_DIRECTORY"]!, isDirectory: true)
try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
let log = documents.appendingPathComponent("Debug.txt")
let previous = documents.appendingPathComponent("Debug.previous.txt")
UserDefaults.standard.set(true, forKey: "AppDiagnosticLog.sessionActive")
UserDefaults.standard.set("2026-01-01T00:00:00.000Z in background; footprint 2900 MiB, available 85 MiB", forKey: "AppDiagnosticLog.lastSeen")
AppDiagnosticLog.shared.start()
AppDiagnosticLog.shared.record("test", "normal diagnostic 3/4")
AppDiagnosticLog.shared.record("test", "error persisted", level: "error")
AppDiagnosticLog.shared.record("test", "Authorization: Bearer abc123")
AppDiagnosticLog.shared.record("test", "https://user:pass@example.com/private?q=1")
AppDiagnosticLog.shared.record("test", "prefix\npassword=secret")
AppDiagnosticLog.shared.record("test", String(repeating: "x", count: 5000))
AppDiagnosticLog.shared.record("test", "opened /var/mobile/Containers/Data/Application/0000/Documents/Projects/demo/main.swift")
// Built at run time: a token-shaped literal in the source would look like a leaked secret to scanners.
let fakeToken = "gh" + "p_" + String(repeating: "Ab1", count: 12)
AppDiagnosticLog.shared.record("test", "mail someone@example.org, key \(fakeToken), {\"token\":\"s3cr3t-value\"}")
AppDiagnosticLog.shared.record("test", "\u{1B}[31mred\u{1B}[0m\tdone")
AppDiagnosticLog.shared.record("test", String(repeating: "word ", count: 600))
for _ in 0..<5 { AppDiagnosticLog.shared.record("test", "same line") }
AppDiagnosticLog.shared.record("test", "after the repeats")
AppDiagnosticLog.shared.remember("on screen; footprint 1 MiB, available 2 MiB")
AppDiagnosticLog.shared.flush()
var text = try String(contentsOf: log, encoding: .utf8)
expect(text.contains("previous session incomplete (last seen 2026-01-01T00:00:00.000Z in background; footprint 2900 MiB, available 85 MiB)"),
       "the last state of an incomplete session")
expect(text.contains("normal diagnostic 3/4"), "plain text is kept")
expect(!text.contains("abc123") && text.contains("Authorization: [redacted] [redacted]"), "credentials")
expect(!text.contains("user:pass") && !text.contains("/private") && text.contains("https://example.com"), "addresses keep scheme and host")
expect(text.contains("prefix ⏎ password=[redacted]") && !text.contains("password=secret"), "multiline text is joined and scrubbed")
expect(!text.contains(String(repeating: "x", count: 40)), "long runs")
expect(text.contains("opened …/main.swift") && !text.contains("/var/mobile"), "paths keep their last component")
expect(!text.contains("someone@example.org") && !text.contains("ghp_") && !text.contains("s3cr3t"), "mail, token shapes, JSON secrets")
expect(text.contains("red done") && !text.contains("\u{1B}"), "terminal escapes")
expect(text.contains(" …(+") && text.split(separator: "\n").allSatisfy { $0.utf8.count < 1400 }, "long text is cut")
expect(text.components(separatedBy: "same line").count == 2 && text.contains("the line above came 4 more times")
       && text.contains("after the repeats"), "repeated lines")
expect(UserDefaults.standard.string(forKey: "AppDiagnosticLog.lastSeen")?.hasSuffix("on screen; footprint 1 MiB, available 2 MiB") == true,
       "the remembered state")
for plain in ["Engine started; mode=tcg, RAM=2304 MiB, interpreter=false", "Auto RAM 1536 → 2304 MiB", "1.5 MiB/s, 3/4 done",
              "clone requested: vm=running, branch=default", "native clone ok: 12 objects, auth=yes"] {
    expect(AppDiagnosticLog.scrub(plain) == plain, "kept as is: " + plain)
}
expect(AppHealthMonitor.duration(42) == "42 s" && AppHealthMonitor.duration(192) == "3 min 12 s"
       && AppHealthMonitor.duration(3725) == "1 h 2 min", "durations")

ProcessDiagnosticCapture.shared.beginStderrRun()
let raw = "RAW_PROGRAM_SECRET_123\n"
raw.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
expect(ProcessDiagnosticCapture.shared.stderrRunOutput().contains(raw), "stderr capture")
var callbackReceived = false
ProcessDiagnosticCapture.shared.onStderrLine = { line in
    if line == "callback check" { precondition(Thread.isMainThread); callbackReceived = true }
}
let callbackLine = "callback check\n"
callbackLine.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
_ = ProcessDiagnosticCapture.shared.stderrRunOutput()
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
expect(callbackReceived, "stderr callback")
let block = String(repeating: "z", count: 4096)
for _ in 0..<20 { block.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) } }
expect(ProcessDiagnosticCapture.shared.stderrRunOutput().utf8.count <= 65536, "stderr bound")
let failure = "\nqemu: fatal error /private/path password=unsafe\n"
failure.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
_ = ProcessDiagnosticCapture.shared.stderrRunOutput()
AppDiagnosticLog.shared.flush()
text = try String(contentsOf: log, encoding: .utf8)
expect(!text.contains(raw) && !text.contains("password=unsafe"), "program output is never persisted")
expect(text.contains("QEMU reported failure") && text.contains("error persisted") && text.contains("3/4"), "classified failures")
// Exercise rollover without writing thousands of records.
try Data(repeating: 65, count: 2 * 1024 * 1024 - 10).write(to: log)
AppDiagnosticLog.shared.record("test", "rollover")
AppDiagnosticLog.shared.flush()
expect(FileManager.default.fileExists(atPath: previous.path), "rollover")
let currentSize = try Data(contentsOf: log).count
let previousSize = try Data(contentsOf: previous).count
expect(currentSize <= 2 * 1024 * 1024 && previousSize <= 2 * 1024 * 1024, "rollover sizes")
AppDiagnosticLog.shared.endSession()
expect(!UserDefaults.standard.bool(forKey: "AppDiagnosticLog.sessionActive")
       && UserDefaults.standard.string(forKey: "AppDiagnosticLog.lastSeen") == nil, "clean end")
print("log regression passed")
