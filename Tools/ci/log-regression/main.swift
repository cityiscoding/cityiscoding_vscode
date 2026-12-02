import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

let documents = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DIAGNOSTIC_TEST_DIRECTORY"]!, isDirectory: true)
try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
let log = documents.appendingPathComponent("Debug.txt")
let previous = documents.appendingPathComponent("Debug.previous.txt")
UserDefaults.standard.set(true, forKey: "AppDiagnosticLog.sessionActive")
AppDiagnosticLog.shared.start()
AppDiagnosticLog.shared.record("test", "normal diagnostic 3/4")
AppDiagnosticLog.shared.record("test", "error persisted", level: "error")
AppDiagnosticLog.shared.record("test", "Authorization: Bearer abc123")
AppDiagnosticLog.shared.record("test", "https://user:pass@example.com/private")
AppDiagnosticLog.shared.record("test", "prefix\npassword=secret")
AppDiagnosticLog.shared.record("test", String(repeating: "x", count: 5000))
AppDiagnosticLog.shared.flush()
var text = try String(contentsOf: log, encoding: .utf8)
precondition(text.contains("previous session incomplete") && text.contains("normal diagnostic"))
precondition(!text.contains("abc123") && !text.contains("user:pass") && !text.contains("password=secret"))
precondition(text.components(separatedBy: "[redacted]").count >= 5)
ProcessDiagnosticCapture.shared.beginStderrRun()
let raw = "RAW_PROGRAM_SECRET_123\n"
raw.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
precondition(ProcessDiagnosticCapture.shared.stderrRunOutput().contains(raw))
var callbackReceived = false
ProcessDiagnosticCapture.shared.onStderrLine = { line in
    if line == "callback check" { precondition(Thread.isMainThread); callbackReceived = true }
}
let callbackLine = "callback check\n"
callbackLine.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
_ = ProcessDiagnosticCapture.shared.stderrRunOutput()
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
precondition(callbackReceived)
let block = String(repeating: "z", count: 4096)
for _ in 0..<20 { block.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) } }
precondition(ProcessDiagnosticCapture.shared.stderrRunOutput().utf8.count <= 65536)
let failure = "\nqemu: fatal error /private/path password=unsafe\n"
failure.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
_ = ProcessDiagnosticCapture.shared.stderrRunOutput()
AppDiagnosticLog.shared.flush()
text = try String(contentsOf: log, encoding: .utf8)
precondition(!text.contains(raw) && !text.contains("password=unsafe"))
precondition(text.contains("QEMU reported failure") && text.contains("error persisted") && text.contains("3/4"))
// Exercise rollover without writing thousands of records.
try Data(repeating: 65, count: 2 * 1024 * 1024 - 10).write(to: log)
AppDiagnosticLog.shared.record("test", "rollover")
AppDiagnosticLog.shared.flush()
precondition(FileManager.default.fileExists(atPath: previous.path))
let currentSize = try Data(contentsOf: log).count
let previousSize = try Data(contentsOf: previous).count
precondition(currentSize <= 2 * 1024 * 1024 && previousSize <= 2 * 1024 * 1024)
AppDiagnosticLog.shared.endSession()
precondition(!UserDefaults.standard.bool(forKey: "AppDiagnosticLog.sessionActive"))
print("log regression passed")
