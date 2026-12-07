"""Verify background and post-QEMU diagnostics never invoke debugger detach traps."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
source = (Path(__file__).resolve().parents[2] / 'Sources/Services/JITStatusService.swift').read_text()
start = source.index('    private func noteLeaving()')
end = source.index('    /// The enabler', start)
part = source[start:end].replace('private ', '')
stub = '''import Foundation
@MainActor final class VirtualMachineService {
 static let shared = VirtualMachineService()
 var startInFlight = false
}
final class AppDiagnosticLog {
 static let shared = AppDiagnosticLog()
 func remember(_ text: String) {}
}
@MainActor final class JITLifecycle {
 enum State { case debugged, entitled }
 var state = State.debugged
 var usesScript = true
 var debuggerAttached = true
 var ownScriptAttached = true
 var adoptedScript = false
 var detachCalls = 0
 var checks = 0
 var messages: [String] = []
 func log(_ text: String, level: String) { messages.append(text) }
 func noteDebuggerState() { checks += 1 }
 func releaseDebuggerIfUnneeded(reason: String) { detachCalls += 1 }
 func waitUntil(seconds: Double, _ check: () -> Bool) async -> Bool { check() }
'''
test = '''
@main struct Check {
 @MainActor static func main() async {
  let service = JITLifecycle()
  service.noteLeaving()
  precondition(service.detachCalls == 0)
  precondition(service.messages.count == 1)
  service.confirmDetachedAfterQEMU()
  try? await Task.sleep(nanoseconds: 50_000_000)
  precondition(service.checks == 1)
  precondition(service.detachCalls == 0)
  precondition(service.messages.count == 2)
  service.debuggerAttached = false
  service.noteLeaving()
  precondition(service.messages.count == 2)
  print("PASS: leaving-app and post-QEMU checks log without debugger traps")
 }
}
'''
swift = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swift:
    raise SystemExit('Set SWIFTC to the Swift compiler')
with tempfile.TemporaryDirectory(prefix='jit-lifecycle-') as directory:
    work = Path(directory)
    (work / 'main.swift').write_text(stub + part + '}\n' + test)
    subprocess.run([swift, '-swift-version', '5', '-parse-as-library', str(work / 'main.swift'), '-o', str(work / 'test')], check=True)
    subprocess.run([str(work / 'test')], check=True)
