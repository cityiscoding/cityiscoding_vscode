"""Test extracted console delivery with UIKit stand-ins, not real SwiftTerm rendering."""
from pathlib import Path
import os
import shutil
import tempfile
import subprocess
s=(Path(__file__).resolve().parents[2]/'Sources/Services/VirtualMachineService.swift').read_text()
start=s.index('    private var heldConsole:')
end=s.index('    public func sendToConsole(',start)
part=s[start:end].replace('private ', '')
stub='''import Foundation
@MainActor final class UIApplication {
 static let shared = UIApplication()
 enum State { case active, inactive, background }
 var applicationState: State = .active
 static let didBecomeActiveNotification = Notification.Name("active")
}
final class AppDiagnosticLog {
 static let shared = AppDiagnosticLog()
 func record(_ category: String, _ message: String) {}
}
@MainActor final class VirtualMachineService {
 static let shared = VirtualMachineService()
 var consoleListeners: [UUID: ([UInt8]) -> Void] = [:]
 var consoleControlListeners: [UUID: ([UInt8]) -> Void] = [:]
'''
test='''
@main struct Check {
 @MainActor static func main() async {
  let service = VirtualMachineService.shared
  var output: [UInt8] = []
  var control: [UInt8] = []
  let controlID = service.addConsoleListener(rendering: false) { control += $0 }
  let id = service.addConsoleListener { output += $0 }
  UIApplication.shared.applicationState = .inactive
  service.deliverToConsoleViews([1,2,3])
  precondition(output.isEmpty)
  UIApplication.shared.applicationState = .background
  service.deliverToConsoleViews([4,5])
  precondition(output.isEmpty)
  precondition(control == [1,2,3,4,5])
  service.startDrawingHeldConsole()
  precondition(output.isEmpty)
  UIApplication.shared.applicationState = .active
  service.startDrawingHeldConsole()
  precondition(output == [1,2,3,4,5])
  output = []
  UIApplication.shared.applicationState = .background
  service.deliverToConsoleViews(Array(repeating: 7, count: 12*1024))
  UIApplication.shared.applicationState = .active
  service.startDrawingHeldConsole()
  precondition(output.count == 4096)
  service.deliverToConsoleViews([8,9])
  try? await Task.sleep(nanoseconds: 150_000_000)
  precondition(output == Array(repeating: 7, count: 12*1024)+[8,9])
  output = []
  service.deliverToConsoleViews(Array(repeating: 6, count: 16*1024))
  precondition(output.count == 4096, "large active batches must also be paced")
  try? await Task.sleep(nanoseconds: 180_000_000)
  precondition(output == Array(repeating: 6, count: 16*1024))
  precondition(control.suffix(16*1024).allSatisfy { $0 == 6 })
  service.removeConsoleListener(id)
  service.removeConsoleListener(controlID)
  print("PASS: inactive/background hold, ordered 4KiB replay, interleaved live bytes")
 }
}
'''
work=Path(tempfile.mkdtemp(prefix='console-replay-'))
p=work/'main.swift';p.write_text(stub+part+'}\n'+test)
swift=os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swift: raise SystemExit('Set SWIFTC to the Swift compiler')
subprocess.run([swift,'-swift-version','5','-parse-as-library',str(p),'-o',str(work/'test')],check=True)
subprocess.run([str(work/'test')],check=True)
shutil.rmtree(work)
