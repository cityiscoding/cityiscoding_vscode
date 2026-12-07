#!/usr/bin/env python3
"""Desktop VM unattended install scripts: assembled as intended and valid sh. Run with python3 -I; override SWIFTC if needed.

Compiles the relevant slices of Sources/Services/GuestScripts.swift on Linux, writes the generated scripts and checks
them with `sh -n`. Device behaviour (installer prompts, package names, GRUB on the serial console) is not covered.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC', str(Path.home() / '.cache/3012-swift/swift-6.1.2-RELEASE-debian12/usr/bin/swiftc'))
SOURCE = (ROOT / 'Sources/Services/GuestScripts.swift').read_text()


def between(start, end):
    i = SOURCE.index(start)
    return SOURCE[i:SOURCE.index(end, i)]


def through(start, end):
    i = SOURCE.index(start)
    j = SOURCE.index(end, i) + len(end)
    return SOURCE[i:j]


SLICE = 'import Foundation\nenum GuestScripts {\n' + ''.join([
    through('    public static let desktopSharesFolder', '    """# + "\\n"\n'),
    through('    public static func alpineInstall(publicKey: String) -> String {', '\n        """\n    }\n'),
    between('    public static let netinstDoneMarker', '    /// Kernel and initrd of the Debian netinst CD'),
    between('    /// Kernel and initrd of the Debian netinst CD', '    /// Runs inside the freshly installed system (in-target)'),
]) + '}\n'

MAIN = r'''
import Foundation
let out = CommandLine.arguments[1]
let alpine = GuestScripts.alpineDesktopInstall(publicKey: "ssh-ed25519 AAAA test")
precondition(alpine.contains("DESKTOP_3012") && alpine.contains("SHARES_3012"), "alpine desktop part missing")
precondition(alpine.contains("setup-alpine -e -f") && alpine.hasSuffix("exit 0\n"), "alpine base install missing")
let preseed = GuestScripts.netinstDesktopPreseed(server: "http://10.0.2.2:1", userPassword: "PW")
for needle in ["passwd/make-user boolean true", "passwd/username string cityiscoding", "xfce4 xfce4-terminal",
               "console=tty1 console=ttyAMA0", "/shares.sh", "cdrom/set-first boolean true"] {
    precondition(preseed.contains(needle), "preseed lacks \(needle)")
}
for gone in ["root-password password", "make-user boolean false", "openssh-server", "cdrom/set-first boolean false"] {
    precondition(!preseed.contains(gone), "preseed still has \(gone)")
}
let grub = GuestScripts.netinstDesktopGrubCommands(server: "S", kernel: GuestScripts.netinstCDKernels[0].0, initrd: GuestScripts.netinstCDKernels[0].1)
precondition(grub[0].hasPrefix("linux /install.a64/vmlinuz ") && grub[1] == "initrd /install.a64/initrd.gz")
try! alpine.write(toFile: out + "/alpine.sh", atomically: true, encoding: .utf8)
try! GuestScripts.netinstDesktopLateScript.write(toFile: out + "/late.sh", atomically: true, encoding: .utf8)
try! GuestScripts.desktopShares.write(toFile: out + "/shares.sh", atomically: true, encoding: .utf8)
let command = GuestScripts.desktopSharesCommand
try! String(command.dropLast()).write(toFile: out + "/command.sh", atomically: true, encoding: .utf8)
'''


class DesktopAutoinstallScripts(unittest.TestCase):
    def test_scripts(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'gs.swift').write_text(SLICE)
            (tmp / 'main.swift').write_text(MAIN)
            subprocess.run([SWIFTC, '-swift-version', '5', str(tmp / 'gs.swift'), str(tmp / 'main.swift'), '-o', str(tmp / 't')],
                           check=True, capture_output=True)
            subprocess.run([str(tmp / 't'), str(tmp)], check=True)
            for name in ['alpine.sh', 'late.sh', 'shares.sh', 'command.sh']:
                result = subprocess.run(['sh', '-n', str(tmp / name)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, f'{name}: {result.stderr}')
            # The chroot part is a heredoc: check it as a script of its own.
            alpine = (tmp / 'alpine.sh').read_text()
            inner = alpine.split("<<'DESKTOP_3012'\n", 1)[1].split('\nDESKTOP_3012\n', 1)[0]
            (tmp / 'inner.sh').write_text(inner + '\n')
            result = subprocess.run(['sh', '-n', str(tmp / 'inner.sh')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('--boot', inner)


if __name__ == '__main__':
    unittest.main()
