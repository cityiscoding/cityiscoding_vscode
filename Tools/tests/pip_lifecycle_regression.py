"""Check extracted PiP lifecycle against framework stand-ins, not an iOS device."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
source = (Path(__file__).resolve().parents[2] / 'Sources/Services/AppPiPService.swift').read_text()
part = source[source.index('    private func didBecomeActive()'):source.index('    // MARK: - Manual control')].replace('private ', '')
stub = 'import Foundation\n@MainActor final class UIApplication {\n static let shared = UIApplication()\n enum State { case active, inactive, background }\n var applicationState: State = .active\n}\n@MainActor final class Controller {\n var stops = 0\n var canStartPictureInPictureAutomaticallyFromInline = false\n func stopPictureInPicture() { stops += 1 }\n}\n@MainActor final class Lifecycle {\n var controller: Controller? = Controller()\n var isActive = false\n var autoEnabled = true\n var requireJIT = true\n var jitEnabledHint = true\n var isSupported = true\n var usesVideoCall = false\n var rearmTask: Task<Void, Never>?\n static let liveInterval: TimeInterval = 0.5\n var interval: TimeInterval?\n var rendered = 0\n func stopFrameTimer() { interval = nil }\n func startFrameTimer(interval: TimeInterval) { self.interval = interval }\n func renderFrame(force: Bool = false) { rendered += 1 }\n func captureTransitionSnapshot() {}\n func ensureController() -> Controller? { controller }\n'
test = '@main struct Check {\n @MainActor static func main() async {\n  let service = Lifecycle()\n  service.isActive = true\n  service.autoEnabled = false\n  service.interval = 0.5\n  service.didBecomeActive()\n  precondition(service.controller!.stops == 1)\n  precondition(service.interval == nil)\n  service.isActive = false\n  UIApplication.shared.applicationState = .background\n  service.interval = 0.5\n  service.didEnterBackground()\n  precondition(service.interval == nil)\n  service.isActive = true\n  service.interval = 0.5\n  service.didEnterBackground()\n  precondition(service.interval == 0.5)\n  service.isActive = false\n  service.autoEnabled = true\n  UIApplication.shared.applicationState = .active\n  service.didBecomeActive()\n  service.willResignActive()\n  UIApplication.shared.applicationState = .background\n  service.didEnterBackground()\n  let before = service.rendered\n  try? await Task.sleep(nanoseconds: 2_100_000_000)\n  precondition(service.rendered == before, "cancelled rearm must not produce frames")\n  UIApplication.shared.applicationState = .active\n  service.didBecomeActive()\n  try? await Task.sleep(nanoseconds: 2_100_000_000)\n  precondition(service.rendered == before + 1)\n  precondition(service.interval == 1)\n  service.usesVideoCall = true\n  service.interval = nil\n  service.didBecomeActive()\n  try? await Task.sleep(nanoseconds: 2_100_000_000)\n  precondition(service.rendered == before + 2)\n  precondition(service.interval == nil, "a video-call source needs no idle frame timer")\n  print("PASS: close on app return, background policy, cancelled rearm, delayed rearm, video-call source without idle frames")\n }\n}\n'
swift = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swift:
    raise SystemExit('Set SWIFTC to the Swift compiler')
with tempfile.TemporaryDirectory(prefix='pip-lifecycle-') as directory:
    work = Path(directory)
    (work / 'main.swift').write_text(stub + part + '}\n' + test)
    subprocess.run([swift, '-swift-version', '5', '-parse-as-library', str(work / 'main.swift'), '-o', str(work / 'test')], check=True)
    subprocess.run([str(work / 'test')], check=True)
