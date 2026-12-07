"""Exercise the real serial audio helper with AVFoundation stand-ins, not a media server."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
source = (Path(__file__).resolve().parents[2] / 'Sources/Services/AppPiPService.swift').read_text()
part = source[source.index('final class PiPAudio:'):source.index('// MARK: - AVKit delegates')].replace('private ', '')
stubs = '''import Foundation
final class AVAudioSession {
 static let shared = AVAudioSession()
 static func sharedInstance() -> AVAudioSession { shared }
 enum Category { case playback, ambient }
 enum Mode { case moviePlayback, normal }
 struct CategoryOptions: OptionSet {
  let rawValue: Int
  static let mixWithOthers = CategoryOptions(rawValue: 1)
 }
 var category: Category = .ambient
 var mode: Mode = .normal
 var categoryOptions: CategoryOptions = []
 func setCategory(_ category: Category, mode: Mode = .normal, options: CategoryOptions) throws {
  self.category = category; self.mode = mode; categoryOptions = options
 }
 func setActive(_ active: Bool) throws {}
}
final class AVAudioPlayer {
 static var permitsPlay = true
 var isPlaying = false
 var numberOfLoops = 0
 var volume: Float = 0
 init(data: Data) throws {}
 func prepareToPlay() {}
 @discardableResult func play() -> Bool { isPlaying = Self.permitsPlay; return isPlaying }
 func stop() { isPlaying = false }
}
'''
test = '''
let audio = PiPAudio()
var errors = 0
audio.onError = { _ in errors += 1 }
audio.startKeepAlive(wav: Data(), mixWithOthers: true, anyPlayback: true)
audio.queue.sync {
 precondition(audio.player?.isPlaying == true)
 audio.player?.stop()
}
audio.startKeepAlive(wav: Data(), mixWithOthers: true, anyPlayback: true)
audio.queue.sync { precondition(audio.player?.isPlaying == true) }
audio.stopKeepAlive()
audio.queue.sync { precondition(audio.player == nil); AVAudioPlayer.permitsPlay = false }
audio.startKeepAlive(wav: Data(), mixWithOthers: true, anyPlayback: true)
audio.queue.sync { precondition(audio.player == nil); precondition(errors == 1); AVAudioPlayer.permitsPlay = true }
audio.startKeepAlive(wav: Data(), mixWithOthers: true, anyPlayback: true)
audio.queue.sync { precondition(audio.player?.isPlaying == true) }
print("PASS: stopped-player recovery, stop, failed-play reporting, retry")
'''
swift = os.environ.get('SWIFTC') or shutil.which('swiftc')
if not swift:
    raise SystemExit('Set SWIFTC to the Swift compiler')
with tempfile.TemporaryDirectory(prefix='pip-audio-') as directory:
    work = Path(directory)
    (work / 'main.swift').write_text(stubs + part + test)
    subprocess.run([swift, '-swift-version', '5', str(work / 'main.swift'), '-o', str(work / 'test')], check=True)
    subprocess.run([str(work / 'test')], check=True)
