"""Run the real PiP proxy with AVKit stand-ins. Not an iOS integration test."""
from pathlib import Path
import os
import shutil
import tempfile
import subprocess
root=Path(__file__).resolve().parents[2]
s=(root/'Sources/Services/AppPiPService.swift').read_text()
proxy=s[s.index('final class PiPProxy:'):s.index('// MARK: - Frame →')]
stubs='''import Foundation
protocol AVPictureInPictureControllerDelegate {}
protocol AVPictureInPictureSampleBufferPlaybackDelegate {}
class AVPictureInPictureController { func invalidatePlaybackState() {} }
struct CMTime { let seconds: Double; static let zero = CMTime(value: 0, timescale: 1); init(value: Int64, timescale: Int32) { seconds = Double(value)/Double(timescale) } }
struct CMTimeRange { init(start: CMTime, duration: CMTime) {} }
struct CMVideoDimensions {}
'''
test='''
let proxy = PiPProxy()
let controller = AVPictureInPictureController()
var result: Bool? = nil
proxy.pictureInPictureController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { result = $0 })
precondition(result == true, "existing app scene restores immediately")
var completions = 0
proxy.pictureInPictureController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { restored in
    precondition(restored)
    completions += 1
})
precondition(completions == 1)
// Restoration must not depend on a main-queue task. Block this thread while AVKit's queue completes.
let finished = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    proxy.pictureInPictureController(controller, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { restored in
        precondition(restored)
        finished.signal()
    })
}
precondition(finished.wait(timeout: .now() + 2) == .success)
proxy.pictureInPictureController(controller, setPlaying: false)
precondition(proxy.pictureInPictureControllerIsPlaybackPaused(controller))
proxy.pictureInPictureController(controller, setPlaying: true)
precondition(!proxy.pictureInPictureControllerIsPlaybackPaused(controller))
print("PASS: immediate restoration, exactly-once completion, no main-queue dependency, play/pause")
'''
work=Path(tempfile.mkdtemp(prefix='pip-restore-'))
p=work/'main.swift';p.write_text(stubs+proxy+test)
swift=os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swift:
    raise SystemExit('Set SWIFTC to the Swift compiler')
subprocess.run([str(swift),'-swift-version','5',str(p),'-o',str(work/'test')],check=True)
subprocess.run([str(work/'test')],check=True)
shutil.rmtree(work)
