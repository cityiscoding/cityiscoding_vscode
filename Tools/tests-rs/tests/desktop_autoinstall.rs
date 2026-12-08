//! Desktop VM unattended installs (Alpine chroot, Debian preseed + late script): assembled as intended and valid sh.
//! Compiles slices of Sources/Services/GuestScripts.swift with swiftc, writes the generated scripts and checks them
//! with `sh -n`. Device behaviour (installer prompts, package downloads, GRUB on the serial console) is not covered;
//! the package names were checked against Alpine v3.25 aarch64 and Debian trixie arm64 indexes (2026-12-09).

use cityiscoding_regression::*;
use std::fs;
use std::process::Command;

/// From `start` through the end of the next `end` (both included).
fn through<'a>(text: &'a str, start: &str, end: &str) -> &'a str {
    let from = text.find(start).unwrap_or_else(|| panic!("marker not found: {start}"));
    let len = text[from..].find(end).unwrap_or_else(|| panic!("end marker not found: {end}")) + end.len();
    &text[from..from + len]
}

/// From `start` (included) up to the next `end` (excluded).
fn upto<'a>(text: &'a str, start: &str, end: &str) -> &'a str {
    let from = text.find(start).unwrap_or_else(|| panic!("marker not found: {start}"));
    let len = text[from..].find(end).unwrap_or_else(|| panic!("end marker not found: {end}"));
    &text[from..from + len]
}

const MAIN: &str = r##"
import Foundation
let out = CommandLine.arguments[1]
func need(_ text: String, _ needles: [String], _ what: String) {
    for n in needles { precondition(text.contains(n), "\(what) lacks \(n)") }
}
let alpine = GuestScripts.alpineDesktopInstall(publicKey: "ssh-ed25519 AAAA test")
need(alpine, ["DESKTOP_3012", "SHARES_3012", "setup-alpine -e -f"], "alpine")
precondition(alpine.hasSuffix("exit 0\n"), "alpine ending")
need(alpine, ["falkon", "fcitx5-unikey", "musl-locales", "tzdata", "Asia/Ho_Chi_Minh", "LANG=vi_VN.UTF-8",
              "cityiscoding-shares-login", "/var/log/cityiscoding-shares.log"], "alpine desktop")
precondition(!alpine.contains("firefox"), "alpine pulls firefox")
let preseed = GuestScripts.netinstDesktopPreseed(server: "http://10.0.2.2:1", userPassword: "PW")
need(preseed, ["passwd/make-user boolean true", "passwd/username string cityiscoding", "xfce4 xfce4-terminal",
               "console=tty1 console=ttyAMA0", "/shares.sh", "cdrom/set-first boolean true",
               "d-i time/zone string Asia/Ho_Chi_Minh", "falkon", "fcitx5-unikey", "fcitx5-frontend-gtk3",
               "fcitx5-frontend-qt6", "vi_VN.UTF-8"], "preseed")
for gone in ["root-password password", "make-user boolean false", "openssh-server", "cdrom/set-first boolean false",
             "time/zone string UTC", "firefox"] {
    precondition(!preseed.contains(gone), "preseed still has \(gone)")
}
// The terminal VM keeps UTC and its package set.
let terminal = GuestScripts.netinstPreseed(server: "S", rootPassword: "PW")
precondition(terminal.contains("d-i time/zone string UTC") && !terminal.contains("falkon"), "terminal preseed changed")
need(GuestScripts.netinstDesktopLateScript, ["Asia/Ho_Chi_Minh", "locale-gen", "cityiscoding-shares.desktop"], "late script")
let grub = GuestScripts.netinstDesktopGrubCommands(server: "S", kernel: GuestScripts.netinstCDKernels[0].0, initrd: GuestScripts.netinstCDKernels[0].1)
precondition(grub[0].hasPrefix("linux /install.a64/vmlinuz ") && grub[1] == "initrd /install.a64/initrd.gz")
try! alpine.write(toFile: out + "/alpine.sh", atomically: true, encoding: .utf8)
try! GuestScripts.netinstDesktopLateScript.write(toFile: out + "/late.sh", atomically: true, encoding: .utf8)
try! GuestScripts.desktopShares.write(toFile: out + "/shares.sh", atomically: true, encoding: .utf8)
try! GuestScripts.desktopRegional.write(toFile: out + "/regional.sh", atomically: true, encoding: .utf8)
try! String(GuestScripts.desktopSharesCommand.dropLast()).write(toFile: out + "/command.sh", atomically: true, encoding: .utf8)
"##;

fn sh_syntax(path: &std::path::Path) {
    let out = Command::new("sh").arg("-n").arg(path).output().expect("sh");
    assert!(out.status.success(), "{}: {}", path.display(), String::from_utf8_lossy(&out.stderr));
}

#[test]
fn desktop_install_scripts() {
    let src = source("Sources/Services/GuestScripts.swift");
    let slice = format!(
        "import Foundation\nenum GuestScripts {{\n{}{}{}{}}}\n",
        through(&src, "    public static let desktopSharesFolder", "    \"\"\"# + \"\\n\"\n"),
        through(&src, "    public static func alpineInstall(publicKey: String) -> String {", "\n        \"\"\"\n    }\n"),
        upto(&src, "    public static let netinstDoneMarker", "    /// Kernel and initrd of the Debian netinst CD"),
        upto(&src, "    /// Kernel and initrd of the Debian netinst CD", "    /// Runs inside the freshly installed system (in-target)"),
    );
    let tmp = TempDir::new("desktop");
    let dir = tmp.path();
    fs::write(dir.join("gs.swift"), slice).unwrap();
    fs::write(dir.join("main.swift"), MAIN).unwrap();
    run_ok(
        Command::new(swiftc()).args(["-swift-version", "5"]).arg(dir.join("gs.swift")).arg(dir.join("main.swift"))
            .arg("-o").arg(dir.join("t")),
        "swiftc (set SWIFTC to another compiler)",
    );
    run_ok(Command::new(dir.join("t")).arg(dir), "script generator");
    for name in ["alpine.sh", "late.sh", "shares.sh", "regional.sh", "command.sh"] {
        sh_syntax(&dir.join(name));
    }
    // The chroot part is a quoted heredoc: it must hold the whole desktop setup and parse on its own.
    let alpine = fs::read_to_string(dir.join("alpine.sh")).unwrap();
    let inner = between(&alpine, "<<'DESKTOP_3012'\n", "\nDESKTOP_3012\n");
    for needle in ["--boot", "cityiscoding-shares-login", "fcitx5/profile", "exit 0"] {
        assert!(inner.contains(needle), "chroot part lacks {needle}");
    }
    fs::write(dir.join("inner.sh"), format!("{inner}\n")).unwrap();
    sh_syntax(&dir.join("inner.sh"));
}
