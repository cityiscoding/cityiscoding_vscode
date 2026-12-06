import Foundation

/// The single JIT script Cityiscoding sends to StikDebug (`script-data`, StikJIT INTEGRATION.md) on iOS 26+ (TXM/SPTM),
/// where attaching a debugger is not enough: every executable region must be prepared through the debug connection.
///
/// Cityiscoding runs its QEMU build in-process. With split-wx, QEMU maps its TCG code buffer twice (RW + RX) and, when a
/// debugger is attached (`P_TRACED`), executes `brk #0x69` with x0 = RX address and x1 = size. StikDebug's default
/// `universal.js` answers 0x69 with an error and leaves the region unprepared, and a debugger without a script just
/// stops the whole app at the `brk`: both looked like "the app froze on Install and boot". This script prepares the
/// region, steps over the `brk` and detaches, so no debugger stays attached while the VM runs (no per-signal round
/// trips). It also understands the universal calls (`brk #0xf00d`, x16 = 0 detach, 1 prepare region). Any other
/// `brk` (for example a Swift runtime trap) makes it detach so the app crashes normally instead of hanging.
///
/// Nothing is sent between `vAttach` and the first `c`. With a pid in the request, StikDebug brings the app back on
/// screen right before it runs the script (RunJSView `resumeTargetApp`), so `vAttach` stops it in the middle of that
/// return, and it stays stopped until `c`. 5.5.0 to 8.5.0 sent `c` as the very next packet; 8.6.0 and 8.6.1 first wrote
/// a marker into the app (`M`) to tell this script from another one, and after a request from the app itself those two
/// builds never ran again (black screen, no log line after "asking StikDebug to attach"; 8.4.0 came back fine the same
/// day). The marker was the only difference in the script, and in the request, inside the window where the app is
/// stopped. How it kept the app stopped is not known (a write to a data page is routine for debugserver), so this is
/// the leading cause by elimination, not a proven one. It is gone; the app takes the first attach after its own
/// VM-start request for this script, as 8.4.0 did. Right before detaching (the app is then stopped at
/// QEMU's `brk` anyway) the script writes a `Report` (`a3012_jit_report_address()`), which the app logs.
///
/// A request with nothing waiting for the debugger (a "turn JIT on" button) gets `Mode.attachOnly`: attach, detach.
///
/// Every other stop goes back to the app at once and every thread runs again (`c`, or `vCont;C<sig>:<tid>;c` to hand
/// a signal back). Until 8.6.1 a signal went back with `vCont;S<sig>:<tid>`: `S` is a single *step* of that one thread
/// while every other thread stays stopped, and the step's own stop (T05) came back into the loop as a new signal, so
/// one thread crawled an instruction at a time for up to 20000 round trips while the main thread never ran: the
/// black, frozen screen after switching back from StikDebug / StosDebug. A traced process stops for every signal,
/// even an ignored one such as SIGPIPE. (StikDebug's universal.js also sends `S`, but it drops the step's stop and
/// continues with `c`.)
enum StikDebugJITScript {
    /// What one request needs from the debugger.
    enum Mode {
        /// A VM start waits for it: stay attached until QEMU's `brk #0x69`, prepare its code buffer, detach.
        case serveQEMU
        /// Nothing waits for it: attach and detach at once, as StikDebug does without a script. CS_DEBUGGED stays
        /// set, and no debugger stays attached to stop the app at every signal while the enabler runs in the
        /// background, where iOS may suspend it.
        case attachOnly
    }

    /// The script for one request. `reportAddress` 0 (a relaunch: another process, another address) skips the
    /// report; it is also written only into the process `pid` names.
    static func source(mode: Mode = .serveQEMU, reportAddress: UInt64, pid: Int32) -> String {
        switch mode {
        case .attachOnly:
            return attachOnlyBody
        case .serveQEMU:
            return "const REPORT_ADDR = 0x\(String(reportAddress, radix: 16))n;\n"
                + "const EXPECTED_PID = \(pid);\n" + body
        }
    }

    private static let attachOnlyBody = #"""
// Cityiscoding (iOS 26 JIT, no VM start waiting): attach and detach at once, as StikDebug does without a script.
// CS_DEBUGGED stays set; nothing stays attached to stop the app while this enabler runs in the background.
const pid = get_pid();
log(`Cityiscoding: attaching to ${pid}`);
log(`Cityiscoding: ${send_command(`vAttach;${pid.toString(16)}`)}`);
log(`Cityiscoding: detach -> ${send_command('D')}`);
"""#

    private static let body = #"""
// Cityiscoding JIT script (QEMU TCG, split-wx). brk #0x69: x0 = RX address, x1 = size -> prepare, skip, detach.
// brk #0xf00d: x16 = 0 detach, 1 prepare region (x0 = address or 0 to allocate, x1 = size), 2 "which script".
// Any other stop goes straight back and every thread runs again. Never `S` (step): it runs one instruction of one
// thread while all the others stay stopped. No packet between `vAttach` and the first `c`: the enabler has just
// brought the app back on screen, and it stays stopped until `c`.
const pid = get_pid();
log(`Cityiscoding: attaching to ${pid}`);
log(`Cityiscoding: ${send_command(`vAttach;${pid.toString(16)}`)}`);
// The app reads the report only for the process the request came from.
const reports = REPORT_ADDR !== 0n && Number(pid) === EXPECTED_PID;
function writeWord(addr, value) {
    return send_command(`M${addr.toString(16)},8:${toLE(value)}`);
}

function le(hex, bytes) {
    let n = 0n;
    const count = Math.min(bytes, hex.length / 2);
    for (let i = count - 1; i >= 0; i--) {
        n = (n << 8n) | BigInt(parseInt(hex.substr(i * 2, 2), 16));
    }
    return n;
}
function toLE(n) {
    let s = '';
    for (let i = 0; i < 8; i++) {
        s += Number(n & 0xFFn).toString(16).padStart(2, '0');
        n >>= 8n;
    }
    return s;
}
function reg(resp, key, bytes) {
    const m = new RegExp(`;${key}:([0-9a-f]{16});`).exec(resp);
    return m ? le(m[1], bytes) : null;
}
function prepareRegion(addr, size) {
    if (size === 0n) { return addr; }
    let page = addr;
    if (addr === 0n) {
        const r = send_command(`_M${size.toString(16)},rx`);
        if (!r || r.length === 0 || r[0] === 'E') {
            log(`Cityiscoding: RX allocation failed (${r})`);
            return 0n;
        }
        page = BigInt(`0x${r}`);
    }
    const res = prepare_memory_region(page, size);
    log(`Cityiscoding: prepared 0x${page.toString(16)} +0x${size.toString(16)} -> ${res}`);
    return page;
}

// Why the script detached, as the app reads it (StikDebugJITScript.Report).
const QEMU_READY = 1, APP_ASKED = 2, APP_TRAP = 3, APP_FAULT = 4, TOO_MANY = 5, SAME_STOP = 6, NO_ANSWER = 7;
const MAX_STOPS = 2000;
const MAX_REPEATS = 50;
let detached = false;
let prepared = 0;
let passed = 0;
let lastPassed = 0;
let continued = 0;
let stops = 0;
let rounds = 0;
function detach(reason, code, cause) {
    if (reports) {
        const sat = (n, max) => BigInt(Math.min(n, max));
        writeWord(REPORT_ADDR, (0xC1n << 56n) | (BigInt(code) << 48n) | (BigInt(cause & 0xFF) << 40n)
            | (BigInt(lastPassed) << 32n) | (sat(passed, 0xFFFF) << 16n) | (sat(continued, 0xFF) << 8n)
            | sat(prepared, 0xFF));
    }
    log(`Cityiscoding: detach (${reason}) -> ${send_command('D')}`);
    detached = true;
}

let lastStop = '';
let repeats = 0;
let silent = 0;
let resp = send_command('c');
while (!detached) {
    if (++rounds > 20000) { detach('too many stops', TOO_MANY, 0); break; }
    if (!resp || resp.length === 0) {
        // No reply: the connection failed. A few more tries, then let the app go.
        if (++silent >= 3) { detach('no answer from debugserver', NO_ANSWER, 0); break; }
        resp = send_command('c');
        continue;
    }
    silent = 0;
    if (resp[0] === 'W' || resp[0] === 'X') { log(`Cityiscoding: process ended (${resp})`); break; }
    if (resp[0] === 'E') { detach(`continue failed (${resp})`, NO_ANSWER, 0); break; }
    const sigMatch = /^[TS]([0-9a-f]{2})/.exec(resp);
    const sig = sigMatch ? parseInt(sigMatch[1], 16) : -1;
    const tidMatch = /thread:([0-9a-f]+);/.exec(resp);
    const tid = tidMatch ? tidMatch[1] : null;
    const pc = reg(resp, '20', 5);
    // A brk stops with EXC_BREAKPOINT, reported as SIGTRAP (T05), pc on the brk itself.
    let insn = 0;
    if (sig === 5 && tid !== null && pc !== null) {
        const insnHex = send_command(`m${pc.toString(16)},4`);
        insn = insnHex && /^[0-9a-f]{8}/.test(insnHex) ? Number(le(insnHex, 4)) : 0;
    }
    if (((insn & 0xFFE0001F) >>> 0) === 0xD4200000) {
        lastStop = '';
        repeats = 0;
        const imm = (insn >>> 5) & 0xFFFF;
        const x0 = reg(resp, '00', 5);
        const x1 = reg(resp, '01', 8);
        const x16 = reg(resp, '10', 8);
        if (imm === 0x69 || (imm === 0xf00d && x16 === 1n)) {
            const page = prepareRegion(x0 === null ? 0n : x0, x1 === null ? 0n : x1);
            send_command(`P0=${toLE(page)};thread:${tid};`);
            send_command(`P20=${toLE(pc + 4n)};thread:${tid};`);
            prepared++;
            if (imm === 0x69) {
                // QEMU allocates its code buffer once per start: nothing else to prepare.
                detach('QEMU code buffer ready', QEMU_READY, 0);
                break;
            }
            resp = send_command('c');
        } else if (imm === 0xf00d && x16 === 2n) {
            // Cityiscoding checking which script is attached: this one already handles brk #0x69.
            send_command(`P0=${toLE(0x3012F00Dn)};thread:${tid};`);
            send_command(`P20=${toLE(pc + 4n)};thread:${tid};`);
            resp = send_command('c');
        } else if (imm === 0xf00d && x16 === 0n) {
            send_command(`P20=${toLE(pc + 4n)};thread:${tid};`);
            detach('requested by app', APP_ASKED, 0);
        } else {
            // A trap in the app (a Swift runtime check is brk #1): detached, it crashes normally instead of hanging.
            log(`Cityiscoding: unexpected brk #0x${imm.toString(16)}`);
            detach('unexpected brk', APP_TRAP, imm);
        }
        continue;
    }
    // Not one of Cityiscoding's calls. One that keeps coming back at the same place, or far too many: let the app
    // go rather than serve it one round trip at a time.
    const key = `${sig}/${tid}/${pc}`;
    repeats = key === lastStop ? repeats + 1 : 0;
    lastStop = key;
    if (repeats >= MAX_REPEATS) { detach(`stop ${resp.slice(0, 3)} keeps coming back`, SAME_STOP, Math.max(sig, 0)); break; }
    if (++stops > MAX_STOPS) { detach('too many stops', TOO_MANY, Math.max(sig, 0)); break; }
    if (sig < 0) {
        log(`Cityiscoding: unparsed reply ${resp.slice(0, 60)}`);
        resp = send_command('c');
    } else if (sig >= 0x91 && sig <= 0x95) {
        // A Mach exception without a signal (0x91 EXC_BAD_ACCESS, 0x92 EXC_BAD_INSTRUCTION, 0x93 EXC_ARITHMETIC...):
        // continuing runs the faulting instruction again, forever. Detached, the app crashes normally.
        detach(`exception 0x${sigMatch[1]}`, APP_FAULT, sig);
        break;
    } else if (sig === 0 || sig === 5 || sig === 0x11) {
        // Nothing to hand back: SIGSTOP (attach, interrupt), a SIGTRAP that is no brk, an exception debugserver
        // reports without a signal. Every thread continues.
        continued++;
        resp = send_command('c');
    } else {
        // A real signal (SIGPIPE, SIGUSR1...) goes to its thread, and every thread continues.
        passed++;
        lastPassed = sig;
        log(`Cityiscoding: signal ${sig} handed back to thread ${tid}`);
        resp = send_command(tid !== null ? `vCont;C${sigMatch[1]}:${tid};c` : `C${sigMatch[1]}`);
    }
}
log(`Cityiscoding: done, prepared ${prepared} region(s), handed back ${passed} signal(s)`);
"""#

    static func base64(mode: Mode = .serveQEMU, reportAddress: UInt64, pid: Int32) -> String {
        Data(source(mode: mode, reportAddress: reportAddress, pid: pid).utf8).base64EncodedString()
    }

    /// What the script did during one attach, written into the app right before it detaches
    /// (`a3012_jit_report_take()`). Byte 7: 0xC1. Byte 6: why it detached. Byte 5: the stop behind it (signal or
    /// exception code; for a trap, the low byte of the brk immediate). Byte 4: the last signal handed back. Bytes 2-3:
    /// signals handed back. Byte 1: stops continued without a signal. Byte 0: regions prepared.
    struct Report: Equatable {
        enum Reason: UInt8 {
            case qemuReady = 1, appAsked, appTrap, appFault, tooManyStops, sameStop, noAnswer
        }
        let reason: Reason?
        let rawReason: UInt8
        let cause: UInt8
        let lastSignal: UInt8
        let signals: Int
        let continued: Int
        let prepared: Int

        init?(raw: UInt64) {
            guard raw >> 56 == 0xC1 else { return nil }
            rawReason = UInt8(truncatingIfNeeded: raw >> 48)
            reason = Reason(rawValue: rawReason)
            cause = UInt8(truncatingIfNeeded: raw >> 40)
            lastSignal = UInt8(truncatingIfNeeded: raw >> 32)
            signals = Int((raw >> 16) & 0xFFFF)
            continued = Int((raw >> 8) & 0xFF)
            prepared = Int(raw & 0xFF)
        }

        /// The detach was one Cityiscoding expects (QEMU's buffer prepared, or the app asked).
        var expected: Bool { reason == .qemuReady || reason == .appAsked }

        var summary: String {
            let why: String
            switch reason {
            case .qemuReady?: why = "QEMU's code buffer prepared"
            case .appAsked?: why = "the app asked"
            case .appTrap?: why = String(format: "a trap in the app (brk, low byte 0x%02x)", cause)
            case .appFault?: why = "\(Self.stopName(cause)) in the app"
            case .tooManyStops?: why = "too many stops (last \(Self.stopName(cause)))"
            case .sameStop?: why = "the same stop kept coming back (\(Self.stopName(cause)))"
            case .noAnswer?: why = "debugserver stopped answering"
            case nil: why = "reason \(rawReason)"
            }
            var text = "Cityiscoding's JIT script detached: \(why); \(prepared) region(s) prepared; \(signals) signal(s) handed back"
            if signals > 0 { text += " (last \(Self.stopName(lastSignal)))" }
            if continued > 0 { text += "; \(continued) other stop(s) continued" }
            return text
        }

        /// debugserver's stop codes: Darwin signal numbers, 0x91... for Mach exceptions without one.
        static func stopName(_ code: UInt8) -> String {
            let exceptions: [UInt8: String] = [0x91: "EXC_BAD_ACCESS", 0x92: "EXC_BAD_INSTRUCTION", 0x93: "EXC_ARITHMETIC",
                                               0x94: "EXC_EMULATION", 0x95: "EXC_SOFTWARE"]
            if let name = exceptions[code] { return name }
            let signals = ["HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "EMT", "FPE", "KILL", "BUS", "SEGV", "SYS", "PIPE",
                           "ALRM", "TERM", "URG", "STOP", "TSTP", "CONT", "CHLD", "TTIN", "TTOU", "IO", "XCPU", "XFSZ",
                           "VTALRM", "PROF", "WINCH", "INFO", "USR1", "USR2"]
            if code >= 1, Int(code) <= signals.count { return "SIG\(signals[Int(code) - 1]) (\(code))" }
            return code == 0 ? "an exception without a signal" : String(format: "stop 0x%02x", code)
        }
    }

    /// Value a script leaves in x0 after Cityiscoding's `brk #0xf00d` / x16 = 2 call when it can serve QEMU.
    static let adoptedMarker: UInt64 = 0x3012F00D
    /// What `adoptAttachedScript`'s thread returns when it found no debugger attached and made no call.
    private static let notTraced: UInt64 = .max

    /// Sent to an already attached StikDebug `universal.js` (it evaluates it with its own globals: x0, x1, tid,
    /// legacyCommands, JIT26Detach, numberToLittleEndianHexString). It teaches universal.js QEMU's `brk #0x69`:
    /// universal.js has already stepped over the brk when a legacy handler runs; the handler prepares the region and
    /// detaches. The marker in x0 tells Cityiscoding the handler is installed.
    static let universalHandler = """
    legacyCommands[0x69] = function (r) { log('Cityiscoding: preparing QEMU JIT region'); prepare_memory_region(x0, x1); JIT26Detach(); };
    send_command(`P0=${numberToLittleEndianHexString(0x3012F00Dn)};thread:${tid};`);
    """

    /// Asks the debugger script already attached (StikDebug or StosDebug connected without Cityiscoding's script,
    /// usually with universal.js) to take Cityiscoding's 0x69 handler. Returns whether it did.
    ///
    /// A debugger stops every thread of the app at the `brk` until its script answers. universal.js answers within a
    /// few round trips; a debugger without a script never does, and then nothing in the app runs until it detaches
    /// (the deadline below cannot fire either). That is why this is tried at most once per attach, and why the caller
    /// keeps a crash mark around it.
    ///
    /// universal.js (2026-03-29) reads the script with `m<address>,<length>`, the length written in decimal where
    /// debugserver reads hex, so it reads more than `length` bytes; its hexToAscii stops at the first NUL. The buffer is
    /// therefore as long as that read and padded with NULs: the read never leaves it, and the script ends where it
    /// should whichever way the length is read.
    enum AdoptAnswer: Equatable {
        /// The script took the handler (universal.js) or is Cityiscoding's own.
        case adopted
        /// The call came back without the marker: the script stepped over it but cannot serve QEMU.
        case refused
        /// Not back within the deadline.
        case noAnswer
        /// No debugger was attached any more when the call was due, so it was not made.
        case detached
    }

    static func adoptAttachedScript(timeout: TimeInterval = 5) async -> AdoptAnswer {
        let bytes = Array(universalHandler.utf8)
        let length = bytes.count
        let capacity = paddedLength(for: length) + 1
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        for (index, byte) in bytes.enumerated() { buffer[index] = CChar(bitPattern: byte) }
        let address = UInt(bitPattern: buffer)
        let result = await onOwnThread(name: "3012.jit.adopt", timeout: timeout) {
            // Looked at again right before the brk (see requestDetach).
            guard a3012_jit_traced() != 0 else {
                UnsafeMutablePointer<CChar>(bitPattern: address)?.deallocate()
                return notTraced
            }
            let value = a3012_jit26_send_script(UnsafePointer<CChar>(bitPattern: address), length)
            // Freed only once the call returned: a script may still read it until then.
            UnsafeMutablePointer<CChar>(bitPattern: address)?.deallocate()
            return value
        }
        guard let result else { return .noAnswer }
        if result == notTraced { return .detached }
        return result == adoptedMarker ? .adopted : .refused
    }

    /// Bytes a script reading `length` may take: `length`, or the decimal digits of `length` read as hex.
    static func paddedLength(for length: Int) -> Int {
        max(length, Int(String(length), radix: 16) ?? length)
    }

    /// The documented universal call `brk #0xf00d`, x16 = 0 (StikJIT INTEGRATION.md "JIT26Detach"): the attached
    /// script detaches. Only for a script known to answer it (Cityiscoding's own, or a universal.js that took the
    /// handler), for the reasons on `adoptAttachedScript`. Returns false when the call did not come back in time.
    static func requestDetach(timeout: TimeInterval = 5) async -> Bool {
        await onOwnThread(name: "3012.jit.detach", timeout: timeout) {
            // Looked at again right before the brk: a debugger that left since the caller checked would turn it
            // into a SIGTRAP that ends the app. Nothing attached means nothing to detach.
            guard a3012_jit_traced() != 0 else { return 0 }
            a3012_jit26_detach()
            return 1
        } != nil
    }

    /// Runs `body` (a `brk` call) on a thread of its own and returns its result, or nil when it has not returned by
    /// `timeout` (the thread is left to finish on its own).
    private static func onOwnThread(name: String, timeout: TimeInterval, _ body: @escaping @Sendable () -> UInt64) async -> UInt64? {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return await withCheckedContinuation { continuation in
            let thread = Thread {
                let value = body()
                if once.claim() { continuation.resume(returning: value) }
            }
            thread.name = name
            thread.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }
}
