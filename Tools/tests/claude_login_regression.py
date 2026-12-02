#!/usr/bin/env python3
"""Foundation helper + detached PTY/FIFO login regression checks; no network or credentials."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = (ROOT / 'Sources/Services/ClaudeCodeSSHService.swift').read_text()
SWIFTC = os.environ.get('SWIFTC', str(Path.home() / '.cache/3012-swift/swift-6.1.2-RELEASE-debian12/usr/bin/swiftc'))

class LoginTests(unittest.TestCase):
    def test_url_helpers(self):
        helpers = SOURCE[SOURCE.index('    nonisolated static func stripANSI'):]
        swift = 'import Foundation\nenum Helpers {\n' + helpers
        swift += r'''
let auth = "https://claude.ai/oauth/authorize?client_id=official&redirect_uri=http%3A%2F%2Flocalhost&state=abc&code_challenge=xyz"
assert(Helpers.findLoginURL(in: auth)?.absoluteString == auth)
assert(Helpers.findLoginURL(in: "https://docs.anthropic.com/setup") == nil)
assert(Helpers.findLoginURL(in: auth.replacingOccurrences(of: "claude.ai", with: "claude.ai.evil.test")) == nil)
assert(Helpers.findLoginURL(in: "https://claude.ai/oauth/authorize?client_id=x") == nil)
assert(Helpers.findLoginURL(in: auth.replacingOccurrences(of: "&state", with: "\r\n  &state"))?.absoluteString == auth)
assert(Helpers.findLoginURL(in: "\u{1b}[32m" + auth + "\u{1b}[0m")?.absoluteString == auth)
assert(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth).isEmpty)
assert(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth + "\u{7}") == [auth])
assert(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth + "\u{1b}\\") == [auth])
print("URL regression cases passed")
'''
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / 'main.swift'; f.write_text(swift)
            subprocess.run([SWIFTC, str(f), '-o', str(Path(tmp) / 'test')], check=True)
            subprocess.run([str(Path(tmp) / 'test')], check=True)

    def test_login_script_pty_fifo(self):
        script = SOURCE.split('static let login = #"""', 1)[1].split('"""#', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp); (root / 'bin').mkdir(); (root / 'run').mkdir()
            cli = root / 'bin/claude'
            cli.write_text('#!/bin/sh\nprintf "https://claude.ai/oauth/authorize?client_id=x&state=y&code_challenge=z&redirect_uri=http%%3A%%2F%%2Flocalhost\\n"\nread -r code\n[ "$code" = test-code ] || exit 3\necho "Login successful"\n')
            cli.chmod(0o755)
            login = root / 'login.sh'; login.write_text(script)
            env = dict(os.environ, HOME=tmp, A3012_LOGIN_DIR=str(root/'run'), PATH=str(root/'bin')+':'+os.environ['PATH'])
            proc = subprocess.Popen(['sh', str(login)], env=env)
            try:
                subprocess.run(['sh', '-c', 'until [ -p "$1/login.fifo" ]; do sleep .02; done; printf "test-code\\n" > "$1/login.fifo"', 'test', str(root/'run')], timeout=5, check=True)
                self.assertEqual(proc.wait(timeout=5), 0)
                self.assertEqual((root/'run/login.done').read_text().strip(), 'exit:0')
                self.assertIn('Login successful', (root/'run/login.out').read_text())
            finally:
                if proc.poll() is None: proc.kill(); proc.wait()

    def test_poll_invariants(self):
        self.assertNotIn('let busy = visible.contains', SOURCE)
        self.assertIn('ProcessInfo.processInfo.systemUptime', SOURCE)
        self.assertIn('kill -0', SOURCE)
        self.assertIn('now - $0 > 180', SOURCE)
        self.assertIn('now - lastTransportAt > 60', SOURCE)
        self.assertIn('let lowered = delta.lowercased()', SOURCE)
        self.assertIn('sleep 1800', SOURCE)
        self.assertIn('D=\\"$D/login-\\(runID)', SOURCE)
        self.assertIn('vm ? AgentAccountStorage.exports(.claude) + vmConfigDir : ""', SOURCE)
        self.assertNotIn('elif [ -f /etc/alpine-release ] && awk', SOURCE)

if __name__ == '__main__': unittest.main()
