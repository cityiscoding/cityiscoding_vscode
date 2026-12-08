//! Claude Code sign-in: URL helpers (compiled with swiftc), the detached PTY/FIFO login script with a fake `claude`,
//! and the polling limits. Replaces Tools/tests/claude_login_regression.py: no network, no credentials.

use cityiscoding_regression::*;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const SERVICE: &str = "Sources/Services/ClaudeCodeSSHService.swift";

#[test]
fn url_helpers() {
    let text = source(SERVICE);
    let start = text.find("    nonisolated static func stripANSI").expect("stripANSI helper");
    // The helpers run to the end of the class, whose closing brace closes `enum Helpers` here.
    let mut swift = String::from("import Foundation\nenum Helpers {\n");
    swift.push_str(&text[start..]);
    swift.push_str(
        r#"
let auth = "https://claude.ai/oauth/authorize?client_id=official&redirect_uri=http%3A%2F%2Flocalhost&state=abc&code_challenge=xyz"
func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: " + what); exit(1) } }
check(Helpers.findLoginURL(in: auth)?.absoluteString == auth, "plain URL")
check(Helpers.findLoginURL(in: "https://docs.anthropic.com/setup") == nil, "docs link is not a sign-in URL")
check(Helpers.findLoginURL(in: auth.replacingOccurrences(of: "claude.ai", with: "claude.ai.evil.test")) == nil, "look-alike host")
check(Helpers.findLoginURL(in: "https://claude.ai/oauth/authorize?client_id=x") == nil, "missing parameters")
check(Helpers.findLoginURL(in: auth.replacingOccurrences(of: "&state", with: "\r\n  &state"))?.absoluteString == auth, "wrapped URL")
check(Helpers.findLoginURL(in: "\u{1b}[32m" + auth + "\u{1b}[0m")?.absoluteString == auth, "ANSI colours")
check(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth).isEmpty, "OSC 777 without terminator")
check(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth + "\u{7}") == [auth], "OSC 777 + BEL")
check(Helpers.openRequestURLs(in: "\u{1b}]777;cityiscoding-open;" + auth + "\u{1b}\\") == [auth], "OSC 777 + ESC \\")
print("URL regression cases passed")
"#,
    );
    let tmp = TempDir::new("url");
    let main = tmp.path().join("main.swift");
    let binary = tmp.path().join("helpers");
    fs::write(&main, swift).unwrap();
    run_ok(Command::new(swiftc()).arg(&main).arg("-o").arg(&binary), "swiftc (set SWIFTC to another compiler)");
    let out = run_ok(&mut Command::new(&binary), "URL helper cases");
    assert!(out.contains("URL regression cases passed"), "{out}");
}

#[test]
fn login_script_pty_fifo() {
    let text = source(SERVICE);
    let script = between(&text, "static let login = #\"\"\"", "\"\"\"#");
    let tmp = TempDir::new("login");
    let root = tmp.path();
    let (bin, run) = (root.join("bin"), root.join("run"));
    fs::create_dir_all(&bin).unwrap();
    fs::create_dir_all(&run).unwrap();
    let cli = bin.join("claude");
    fs::write(
        &cli,
        "#!/bin/sh\nprintf 'https://claude.ai/oauth/authorize?client_id=x&state=y&code_challenge=z&redirect_uri=http%%3A%%2F%%2Flocalhost\\n'\n\
         read -r code\n[ \"$code\" = test-code ] || exit 3\necho \"Login successful\"\n",
    )
    .unwrap();
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
    let login = root.join("login.sh");
    fs::write(&login, script).unwrap();

    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    // Own process group, output discarded: whatever happens, nothing it starts survives the test.
    let mut group = ProcessGroup::spawn(
        Command::new("sh")
            .arg(&login)
            .env("HOME", root)
            .env("A3012_LOGIN_DIR", &run)
            .env("PATH", path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null()),
    );
    let child = &mut group.0;

    // The code goes in through the FIFO the script holds open, as the app sends it over SSH.
    let fifo = run.join("login.fifo");
    let started = Instant::now();
    while !fs::metadata(&fifo).map(|m| m.file_type().is_fifo()).unwrap_or(false) {
        if started.elapsed() > Duration::from_secs(5) {
            let _ = child.kill();
            let _ = child.wait();
            panic!("login.fifo never appeared");
        }
        thread::sleep(Duration::from_millis(20));
    }
    // Non-blocking open with a limit: a script that died before reading must fail the test, not hang it.
    let mut f = open_fifo_writer(&fifo, Duration::from_secs(10)).unwrap_or_else(|e| {
        thread::sleep(Duration::from_millis(500));
        let state = child.try_wait().ok().flatten().map(|s| s.to_string()).unwrap_or_else(|| "running".into());
        panic!(
            "no reader opened login.fifo within 10 s ({e}); login script {state}\nlogin.done: {:?}\nlogin.rc: {:?}\nlogin.out:\n{}",
            fs::read_to_string(run.join("login.done")).unwrap_or_default(),
            fs::read_to_string(run.join("login.rc")).unwrap_or_default(),
            fs::read_to_string(run.join("login.out")).unwrap_or_default()
        )
    });
    f.write_all(b"test-code\n").expect("write code");
    drop(f);

    let status = wait_with_deadline(child, Duration::from_secs(20), "login script");
    let out = fs::read_to_string(run.join("login.out")).unwrap_or_default();
    assert!(status.success(), "login script exit {status}\n{out}");
    assert_eq!(fs::read_to_string(run.join("login.done")).unwrap().trim(), "exit:0", "{out}");
    assert!(out.contains("Login successful"), "{out}");
}

/// The limits are named constants now; the old test matched literal expressions (`> 60`, `> 180`) and broke when
/// 8.0.0 changed the transport limit to 150 s without changing behaviour.
#[test]
fn poll_limits() {
    let text = source(SERVICE);
    let transport = swift_time_constant(&text, "loginTransportLimit");
    let idle = swift_time_constant(&text, "loginIdleLimit");
    let url = swift_time_constant(&text, "loginURLLifetime");
    let total = swift_time_constant(&text, "loginTotalLimit");
    let poll = swift_time_constant(&text, "loginPollTimeout");
    // Several polls must fit before a busy VM's sign-in is dropped.
    assert!(transport >= 4.0 * poll, "transport limit {transport} s < 4 polls of {poll} s");
    // An emulated CPU takes minutes to start the CLI: the idle wait must allow that.
    assert!(idle >= 120.0, "idle limit {idle} s too short for an emulated CPU");
    // The sign-in page must stay usable long enough to log in on the phone, and the whole wait must cover it.
    assert!(url >= 10.0 * 60.0 && total > url, "URL lifetime {url} s, total {total} s");
    for name in ["loginTransportLimit", "loginIdleLimit", "loginURLLifetime", "loginTotalLimit", "loginPollTimeout"] {
        assert!(text.contains(&format!("Self.{name}")), "{name} is declared but not used");
    }
    // Uptime, not wall clock (sleep/clock changes); the CLI's liveness by its pid; the FIFO kept open long enough.
    for needle in [
        "ProcessInfo.processInfo.systemUptime",
        "kill -0",
        "let lowered = delta.lowercased()",
        "sleep 1800",
        "D=\\\"$D/login-\\(runID)",
        "vm ? AgentAccountStorage.exports(.claude) + vmConfigDir : \"\"",
    ] {
        assert!(text.contains(needle), "missing: {needle}");
    }
    for gone in ["let busy = visible.contains", "elif [ -f /etc/alpine-release ] && awk"] {
        assert!(!text.contains(gone), "regressed: {gone}");
    }
}
