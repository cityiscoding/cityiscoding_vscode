#!/usr/bin/env python3
"""AppHealthMonitor on Linux (no iOS): a real SIGSTOP/SIGCONT of the process is logged as a gap, a main thread
blocked while "in the background" is logged with the stack reader's output, and its end is logged. Run with
python3 -I; override SWIFTC if needed."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC', str(Path.home() / '.cache/3012-swift/swift-6.1.2-RELEASE-debian12/usr/bin/swiftc'))
MAIN = r'''
import Foundation
@main struct Check {
    static func main() {
        AppDiagnosticLog.shared.start()
        let monitor = AppHealthMonitor.shared
        monitor.start()
        monitor.mainStack = { "#0 Cityiscoding+0x1234 stub" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            monitor.sceneMoved(toForeground: false)
            print("ready"); fflush(stdout)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { Thread.sleep(forTimeInterval: 3.5) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { AppDiagnosticLog.shared.flush(); exit(0) }
        dispatchMain()
    }
}
'''

with tempfile.TemporaryDirectory(prefix='health-monitor-') as directory:
    work = Path(directory)
    (work / 'main.swift').write_text(MAIN)
    (work / 'logs').mkdir()
    subprocess.run([SWIFTC, '-swift-version', '5', '-parse-as-library', '-D', 'DIAGNOSTIC_TESTING',
                    str(ROOT / 'Sources/Services/AppDiagnosticLog.swift'), str(work / 'main.swift'),
                    '-o', str(work / 'check')], check=True)
    env = dict(os.environ, DIAGNOSTIC_TEST_DIRECTORY=str(work / 'logs'))
    process = subprocess.Popen([str(work / 'check')], stdout=subprocess.PIPE, env=env, text=True)
    assert process.stdout.readline().strip() == 'ready'
    time.sleep(1)
    process.send_signal(signal.SIGSTOP)
    time.sleep(5)
    process.send_signal(signal.SIGCONT)
    assert process.wait(timeout=30) == 0
    log = (work / 'logs' / 'Debug.txt').read_text()
    lines = [line for line in log.splitlines() if '[hang]' in line or 'did not run' in line]
    assert any('process did not run for 5 s' in line or 'process did not run for 6 s' in line for line in lines), lines
    assert any('main thread blocked' in line and 'in the background' in line for line in lines), lines
    assert any('main thread: #0 Cityiscoding+0x1234 stub' in line for line in lines), lines
    assert any('main thread answered after 3.' in line for line in lines), lines
    # The stop itself must not be reported as a main-thread hang.
    assert sum('main thread blocked' in line for line in lines) == 1, lines
    print('PASS: SIGSTOP gap logged, background main-thread hang with stack, recovery, no false hang')
