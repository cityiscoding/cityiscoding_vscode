//! Shared helpers for the regression tests: repository paths, temporary folders, Swift source extraction and
//! processes with a deadline. Standard library only.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The repository root (this crate lives in `Tools/tests-rs`).
pub fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().expect("repository root")
}

/// A source file of the repository, as text.
pub fn source(relative: &str) -> String {
    let path = repo_root().join(relative);
    fs::read_to_string(&path).unwrap_or_else(|e| panic!("cannot read {}: {e}", path.display()))
}

/// A folder removed when dropped.
pub struct TempDir(PathBuf);

impl TempDir {
    pub fn new(tag: &str) -> TempDir {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        let path = env::temp_dir().join(format!("cityiscoding-{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&path).expect("create temp dir");
        TempDir(path)
    }
    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The text between `start` and the next `end` after it.
pub fn between<'a>(text: &'a str, start: &str, end: &str) -> &'a str {
    let from = text.find(start).unwrap_or_else(|| panic!("marker not found: {start}")) + start.len();
    let len = text[from..].find(end).unwrap_or_else(|| panic!("end marker not found: {end}"));
    &text[from..from + len]
}

/// The value of `static let <name>: TimeInterval = <a> [* <b> ...]` in Swift source, in seconds.
pub fn swift_time_constant(text: &str, name: &str) -> f64 {
    let needle = format!("static let {name}: TimeInterval = ");
    let line = text
        .lines()
        .find(|l| l.contains(&needle))
        .unwrap_or_else(|| panic!("constant {name} not found"));
    let expr = line.split(&needle).nth(1).unwrap().trim();
    expr.split('*')
        .map(|factor| factor.trim().parse::<f64>().unwrap_or_else(|_| panic!("{name}: not a number product: {expr}")))
        .product()
}

/// The swiftc to use: `SWIFTC`, the toolchain this machine keeps under ~/.cache, or `swiftc` on PATH.
pub fn swiftc() -> PathBuf {
    if let Some(path) = env::var_os("SWIFTC") {
        return PathBuf::from(path);
    }
    if let Some(home) = env::var_os("HOME") {
        let local = PathBuf::from(home).join(".cache/3012-swift/swift-6.1.2-RELEASE-debian12/usr/bin/swiftc");
        if local.exists() {
            return local;
        }
    }
    PathBuf::from("swiftc")
}

/// Waits for a child up to `limit`; kills it and panics when it takes longer.
pub fn wait_with_deadline(child: &mut Child, limit: Duration, what: &str) -> ExitStatus {
    let started = Instant::now();
    loop {
        if let Some(status) = child.try_wait().expect("wait") {
            return status;
        }
        if started.elapsed() > limit {
            let _ = child.kill();
            let _ = child.wait();
            panic!("{what} did not finish within {limit:?}");
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// Runs a command to completion and panics with its output when it fails.
pub fn run_ok(command: &mut Command, what: &str) -> String {
    let output = command.output().unwrap_or_else(|e| panic!("{what}: cannot start: {e}"));
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    if !output.status.success() {
        panic!("{what} failed ({}):\n{stdout}\n{}", output.status, String::from_utf8_lossy(&output.stderr));
    }
    stdout
}
