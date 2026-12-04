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
/// Right after attaching, while the app is stopped, it writes the request's nonce into the app's marker
/// (`a3012_jit_marker_address()`, an `M` packet) and clears it again before detaching: that is how the app tells this script from another one (StikDebug's
/// own `universal.js` when the user connects from StikDebug, which answers QEMU's `brk #0x69` with 0xE0000069 and
/// leaves the region unprepared) without executing a `brk` to ask.
enum StikDebugJITScript {
    /// The script for one request. `markerAddress` 0 (a relaunch: another process, another address) skips the marker;
    /// it is also written only into the process `pid` names.
    static func source(markerAddress: UInt64, nonce: UInt64, pid: Int32) -> String {
        let header = "const MARKER_ADDR = 0x\(String(markerAddress, radix: 16))n;\n"
            + "const MARKER = 0x\(String(nonce, radix: 16))n;\n"
            + "const EXPECTED_PID = \(pid);\n"
        return header + body
    }

    private static let body = #"""
// Cityiscoding JIT script (QEMU TCG, split-wx). brk #0x69: x0 = RX address, x1 = size -> prepare, skip, detach.
// brk #0xf00d: x16 = 0 detach, x16 = 1 prepare region (x0 = address or 0 to allocate, x1 = size).
const pid = get_pid();
log(`Cityiscoding: attaching to ${pid}`);
log(`Cityiscoding: ${send_command(`vAttach;${pid.toString(16)}`)}`);
// The app reads this to know its own script is attached (only for the process the request came from).
const marks = MARKER_ADDR !== 0n && MARKER !== 0n && Number(pid) === EXPECTED_PID;
function writeMarker(value) {
    if (!marks) { return; }
    log(`Cityiscoding: marker ${value === 0n ? 'cleared' : 'set'} -> ${send_command(`M${MARKER_ADDR.toString(16)},8:${toLE(value)}`)}`);
}
writeMarker(MARKER);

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

let detached = false;
let prepared = 0;
let rounds = 0;
function detach(reason) {
    writeMarker(0n);
    log(`Cityiscoding: detach (${reason}) -> ${send_command('D')}`);
    detached = true;
}
function resume(resp) {
    return (resp && /^[TS]/.test(resp)) ? resp : send_command('c');
}

let resp = send_command('c');
while (!detached) {
    rounds++;
    if (rounds > 20000) { detach('too many stops'); break; }
    if (!resp || resp.length === 0) { resp = send_command('c'); continue; }
    if (resp[0] === 'W' || resp[0] === 'X') { log(`Cityiscoding: process ended (${resp})`); break; }
    const sigMatch = /^[TS]([0-9a-f]{2})/.exec(resp);
    const tidMatch = /thread:([0-9a-f]+);/.exec(resp);
    const pc = reg(resp, '20', 5);
    if (!sigMatch || !tidMatch || pc === null) {
        if (sigMatch) {
            resp = resume(send_command(`C${sigMatch[1]}`));
        } else {
            log(`Cityiscoding: unparsed stop ${resp}`);
            resp = send_command('c');
        }
        continue;
    }
    const tid = tidMatch[1];
    const insnHex = send_command(`m${pc.toString(16)},4`);
    const insn = insnHex && insnHex.length >= 8 ? Number(le(insnHex, 4)) : 0;
    const isBrk = ((insn & 0xFFE0001F) >>> 0) === 0xD4200000;
    if (!isBrk) {
        // A real signal: hand it back to the thread.
        resp = resume(send_command(`vCont;S${sigMatch[1]}:${tid}`));
        continue;
    }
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
            detach('QEMU code buffer ready');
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
        detach('requested by app');
    } else {
        log(`Cityiscoding: unexpected brk #0x${imm.toString(16)}`);
        detach('unexpected brk');
    }
}
log(`Cityiscoding: done, prepared ${prepared} region(s)`);
"""#

    static func base64(markerAddress: UInt64, nonce: UInt64, pid: Int32) -> String {
        Data(source(markerAddress: markerAddress, nonce: nonce, pid: pid).utf8).base64EncodedString()
    }

    /// Value a script leaves in x0 after Cityiscoding's `brk #0xf00d` / x16 = 2 call when it can serve QEMU.
    static let adoptedMarker: UInt64 = 0x3012F00D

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
            let value = a3012_jit26_send_script(UnsafePointer<CChar>(bitPattern: address), length)
            // Freed only once the call returned: a script may still read it until then.
            UnsafeMutablePointer<CChar>(bitPattern: address)?.deallocate()
            return value
        }
        guard let result else { return .noAnswer }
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
