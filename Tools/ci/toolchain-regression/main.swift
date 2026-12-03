// Runs the toolchain install job (ToolchainJob) against stub package managers and checks what it reports.
// Built with: swiftc Sources/Services/{GuestScripts,GuestToolScripts,LinuxDistroCatalog,ToolchainCatalog}.swift
//             Sources/Models/AgentAccounts.swift Tools/ci/toolchain-regression/main.swift
// `toolchain-test --list` prints "<system> <group> <package>" lines instead (for checking names against the indexes).
import Foundation

let systems: [ToolchainSystem] = [.alpine, .debian, .ubuntu, .openwrt, .void]

if CommandLine.arguments.dropFirst().first == "--list" {
    for system in systems {
        for group in ToolchainCatalog.groups(for: system, profile: .full) {
            for package in group.packages { print("\(system.rawValue) \(group.id) \(package)") }
        }
    }
    exit(0)
}

// MARK: - Catalog

for system in systems {
    let full = ToolchainCatalog.groups(for: system, profile: .full)
    precondition(Set(full.map(\.id)).count == full.count, "duplicate group id on \(system)")
    precondition(full.first?.id == "base" && !(full.first?.packages.isEmpty ?? true), "base group first on \(system)")
    // "Gọn" must stay light: no LLVM, debugger or cmake right after the first boot.
    let lean = ToolchainCatalog.groups(for: system, profile: .minimal).flatMap(\.packages)
    for heavy in ["clang", "lld", "gdb", "cmake", "go", "golang-go", "rust", "rustc"] {
        precondition(!lean.contains(heavy), "\(heavy) in the lean profile on \(system)")
    }
    let compiler = ["alpine": "build-base", "debian": "build-essential", "ubuntu": "build-essential", "openwrt": "gcc", "void": "base-devel"]
    precondition(lean.contains(compiler[system.rawValue]!), "no compiler in the lean profile on \(system)")
    precondition(system.hasNode || full.first { $0.id == "node" }?.packages.isEmpty == true, "OpenWrt has no Node.js packages")
}
precondition(ToolchainCatalog.groups(for: .debian, profile: .full).first { $0.id == "more" }?.packages.contains("nim") == false,
             "Debian 13 has no nim")

// MARK: - Job against stub package managers

let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("toolchain-test-\(UUID().uuidString)")
let bin = work.appendingPathComponent("bin")
try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)

func file(_ url: URL, _ text: String, executable: Bool = false) {
    try! text.write(to: url, atomically: true, encoding: .utf8)
    if executable { try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
}

// The stubs read SCENARIO. apt-cache knows every name except "ghost"; apk does not know "ghost" either.
file(bin.appendingPathComponent("apt-cache"), """
#!/bin/sh
[ "$1" = policy ] || exit 0
shift
for p in "$@"; do
  [ "$p" = ghost ] && continue
  printf '%s:\\n  Installed: (none)\\n  Candidate: 1.0-1\\n  Version table:\\n' "$p"
done
""", executable: true)
file(bin.appendingPathComponent("dpkg"), "#!/bin/sh\nexit 0\n", executable: true)
file(bin.appendingPathComponent("apt-get"), """
#!/bin/sh
for a in "$@"; do case "$a" in update) echo "Hit:1 http://ports.ubuntu.com/ubuntu-ports noble InRelease"; exit 0 ;; install) break ;; esac; done
for a in "$@"; do [ "$a" = ghost ] && { echo "E: Unable to locate package ghost"; exit 100; }; done
echo "Get:1 http://ports.ubuntu.com/ubuntu-ports noble/main arm64 bind9-dnsutils arm64 1:9.18 [150 kB]"
echo "Unpacking bind9-dnsutils (1:9.18) ..."
echo "Setting up bind9-dnsutils (1:9.18) ..."
case "$SCENARIO" in
  dpkg-error) echo "dpkg: error processing package python3 (--configure):"; echo "E: Sub-process /usr/bin/dpkg returned an error code (1)"; exit 100 ;;
  offline) echo "Err:2 http://ports.ubuntu.com/ubuntu-ports noble/main arm64 python3 arm64 3.12"; echo "  Temporary failure resolving 'ports.ubuntu.com'"
           echo "E: Failed to fetch http://ports.ubuntu.com/pool/main/p/python3.12/python3_3.12_arm64.deb  Temporary failure resolving 'ports.ubuntu.com'"; exit 100 ;;
esac
exit 0
""", executable: true)
file(bin.appendingPathComponent("apk"), """
#!/bin/sh
for a in "$@"; do
  if [ "$a" = ghost ]; then
    echo "ERROR: unable to select packages:"; echo "  ghost (no such package):"; echo "    required by: world[ghost]"; exit 1
  fi
done
echo "(1/2) Installing bind-libs (9.20-r0)"
echo "(2/2) Installing bind-tools (9.20-r0)"
[ "$SCENARIO" = offline ] && { echo "ERROR: python3-3.12.8-r0: network error (check Internet connection and firewall)"; exit 1; }
exit 0
""", executable: true)
file(bin.appendingPathComponent("xbps-install"), """
#!/bin/sh
for a in "$@"; do [ "$a" = ghost ] && { echo "ERROR: Package 'ghost' not found in repository pool."; exit 2; }; done
echo "[*] Downloading packages"
echo "bind-utils-9.20_1: unpacking ..."
echo "bind-utils-9.20_1: configuring ..."
[ "$SCENARIO" = offline ] && { echo "ERROR: [reposync] failed to fetch file \\`https://repo-default.voidlinux.org/current/aarch64/aarch64-repodata': Temporary failure in name resolution"; exit 1; }
exit 0
""", executable: true)
let lists = work.appendingPathComponent("lists")
try FileManager.default.createDirectory(at: lists, withIntermediateDirectories: true)
file(lists.appendingPathComponent("ports_dists_noble_main_binary-arm64_Packages"), "")
file(work.appendingPathComponent("stamp"), "")

func runJob(_ system: ToolchainSystem, _ packages: [String], scenario: String) -> (ToolchainJob.Outcome, String) {
    let dir = work.appendingPathComponent("job-\(system.rawValue)-\(scenario)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let script = dir.appendingPathComponent("job.sh")
    file(script, ToolchainJob.script(system: system, packages: packages, lowPriority: true))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script.path]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = bin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
    env["SCENARIO"] = scenario
    env["A3012_TOOLCHAIN_DIR"] = dir.path
    env["A3012_APT_LISTS"] = lists.path
    env["A3012_APT_STAMP"] = work.appendingPathComponent("stamp").path
    env["A3012_APT_HEAL"] = "/nonexistent"
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try! process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let result = (try? String(contentsOf: dir.appendingPathComponent("result"), encoding: .utf8)) ?? ""
    return (ToolchainJob.parseResult(result, exitCode: Int(process.terminationStatus), logTail: output), output)
}

func expect(_ condition: Bool, _ message: String, _ output: String) {
    if !condition {
        print("FAIL: \(message)\n--- job output ---\n\(output)")
        exit(1)
    }
}

for system in systems {
    let base = system.usesApt ? ["bind9-dnsutils", "python3"] : (system == .void ? ["bind-utils", "python3"] : ["bind-tools", "python3"])
    var (outcome, output) = runJob(system, base, scenario: "ok")
    expect(outcome.status == .ok && outcome.unavailable.isEmpty, "\(system) ok: \(outcome)", output)
    expect(output.contains("bind"), "\(system) ok: progress lines reach the log", output)

    (outcome, output) = runJob(system, base + ["ghost"], scenario: "ok")
    expect(outcome.status == .ok && outcome.unavailable == ["ghost"], "\(system) unknown name skipped: \(outcome)", output)

    (outcome, output) = runJob(system, base, scenario: "offline")
    expect(outcome.status == .network, "\(system) offline is a network problem: \(outcome)", output)
    expect(outcome.error.lowercased().contains("network") || outcome.error.contains("Temporary failure"), "\(system) offline error line: \(outcome)", output)
}
// The reported bug: a dpkg failure after "Setting up bind9-dnsutils" was shown as "network lost".
for system in [ToolchainSystem.debian, .ubuntu] {
    let (outcome, output) = runJob(system, ["bind9-dnsutils", "python3"], scenario: "dpkg-error")
    expect(outcome.status == .failed, "\(system) dpkg error is not a network problem: \(outcome)", output)
    expect(outcome.error.hasPrefix("E: Sub-process /usr/bin/dpkg"), "\(system) dpkg error line shown: \(outcome)", output)
}

// MARK: - Detached launch, poll and result

func sh(_ script: String) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = bin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
    env["SCENARIO"] = "ok"
    process.environment = env
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try! process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    // VMGuestSSH.run trims newlines at both ends of an answer: parse what the app parses.
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
}

let detached = work.appendingPathComponent("detached").path
let job = ToolchainJob.script(system: .alpine, packages: ["bind-tools", "ghost"], lowPriority: false)
let launched = sh(ToolchainJob.launchScript(job: job, directory: detached))
expect(launched.contains("tc-started"), "launch starts the job: \(launched)", launched)
var offset = 0
var log = ""
var final: ToolchainJob.Outcome?
for _ in 0..<100 {
    guard let poll = ToolchainJob.parsePoll(sh(ToolchainJob.pollScript(offset: offset, chunk: 40, directory: detached))) else {
        expect(false, "poll answer parses", "")
        break
    }
    expect(poll.next >= offset, "poll offset only grows", log)
    offset = poll.next
    log += poll.log
    if let code = poll.exitCode {
        // Read what the small chunks have not reached yet.
        while let rest = ToolchainJob.parsePoll(sh(ToolchainJob.pollScript(offset: offset, directory: detached))), !rest.log.isEmpty {
            offset = rest.next
            log += rest.log
        }
        final = ToolchainJob.parseResult(poll.result, exitCode: code, logTail: log)
        break
    }
    Thread.sleep(forTimeInterval: 0.1)
}
expect(final?.status == .ok && final?.unavailable == ["ghost"], "detached job result: \(String(describing: final))", log)
expect(log.contains("(2/2) Installing bind-tools") && log.contains("not available here: ghost"), "detached log read in pieces", log)
precondition(ToolchainJob.parsePoll("__DONE:\n__NEXT:0\n") == nil, "a cut answer is not a poll")
precondition(ToolchainJob.parsePoll("__DONE:0\n__NEXT:5\n__RESULT\nstatus=ok\n__LOG\nabc") == nil, "no end marker: cut half way")
// The case that left the app at 0 % "reconnecting": nothing new in the log, then the job finished, newlines trimmed.
let quiet = ToolchainJob.parsePoll("__ALIVE\n__DONE:\n__NEXT:7\n__RESULT\n__LOG\n\n__TC_END__")
precondition(quiet?.alive == true && quiet?.log == "" && quiet?.next == 7, "a quiet poll parses: \(String(describing: quiet))")
let finished = ToolchainJob.parsePoll("__DONE:0\n__NEXT:9\n__RESULT\nstatus=ok\nunavailable=\nerror=\n__LOG\n\n__TC_END__")
precondition(finished?.exitCode == 0 && finished?.result.contains("status=ok") == true, "a finished poll parses")
let chunk = ToolchainJob.parsePoll("__DONE:\n__NEXT:4\n__RESULT\n__LOG\nab\n\n\n__TC_END__")
precondition(chunk?.log == "ab\n\n", "the chunk keeps its own line breaks: \(String(describing: chunk?.log))")

try? FileManager.default.removeItem(at: work)
print("toolchain regression passed")
