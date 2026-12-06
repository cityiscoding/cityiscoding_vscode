// Runs Cityiscoding's iOS 26 JIT script, as the app's Swift code generates it, against a fake debugserver and checks
// how it answers every kind of stop: the app must never be left with threads stopped, nothing may be sent between
// `vAttach` and the first continue (StikDebug brings the app on screen right before the script runs; 8.6.0-8.6.1's
// marker write in that window is the leading suspect for the app never running again), and every detach must be one
// the app can explain from the report the script writes into it. The fake checks the packet order only: it cannot
// reproduce the device freeze itself.
//
// Usage: node test.mjs <binary built from main.swift and Sources/Services/StikDebugJITScript.swift>
//
// The fake follows debugserver's GDB-remote behaviour where it matters to the script:
// - a stop is "T<signal>thread:<tid>;…;<reg>:<16 hex, little endian>;…" with x0…x30, sp and pc (00…20);
// - `c` and `C<sig>` continue every thread; in `vCont`, a thread without an action and without a default action
//   stays suspended, and `s` / `S<sig>` run one instruction of that thread and stop it again with T05;
// - a signal given back is delivered only if that thread's stop was a signal (not a brk, a fault or a step);
// - a brk whose pc was not moved, and a fault (EXC_BAD_ACCESS), happen again as soon as the thread runs.
import { execFileSync } from 'node:child_process';
import vm from 'node:vm';

const tool = process.argv[2];
if (!tool) {
    console.error('usage: node test.mjs <jit-script binary>');
    process.exit(2);
}

const PID = 4242;
const REPORT_ADDR = 0x100c4c008n;
const MAIN = 0x100, WORKER = 0x101, QEMU = 0x102;
const NOP = 0xd503201f;
const brk = (imm) => (0xd4200000 | (imm << 5)) >>> 0;

function scriptFor(mode, report, pid) {
    return execFileSync(tool, ['source', mode, report.toString(16), String(pid)], { encoding: 'utf8' });
}

function hex64(n) {
    let text = '';
    for (let i = 0; i < 8; i++) {
        text += Number(n & 0xffn).toString(16).padStart(2, '0');
        n >>= 8n;
    }
    return text;
}

function fromLE(hex) {
    let n = 0n;
    for (let i = hex.length / 2 - 1; i >= 0; i--) { n = (n << 8n) | BigInt(parseInt(hex.substr(i * 2, 2), 16)); }
    return n;
}

/// Thrown when every thread runs and nothing stops: `c` would just wait, the healthy state while attached.
class Idle extends Error {}

class FakeDebugserver {
    constructor(events, { silent = false } = {}) {
        this.events = events.map((event) => ({ ...event }));
        this.silent = silent;
        this.threads = new Map([MAIN, WORKER, QEMU].map((tid) => [tid, { regs: new Array(0x21).fill(0n), stop: null, suspended: false }]));
        this.memory = new Map();
        this.packets = [];
        this.delivered = [];
        this.prepared = [];
        this.regWrites = [];
        this.memoryWrites = [];
        this.steps = 0;
        this.leftSuspended = 0;
        this.attached = false;
        this.detached = false;
        this.current = MAIN;
        for (const event of this.events) {
            if (event.pc !== undefined) { this.write32(event.pc, event.kind === 'brk' ? brk(event.imm) : NOP); }
        }
    }

    write32(address, value) {
        for (let i = 0; i < 4; i++) { this.memory.set(address + BigInt(i), (value >>> (8 * i)) & 0xff); }
    }

    word(address) {
        let n = 0n;
        for (let i = 7; i >= 0; i--) { n = (n << 8n) | BigInt(this.memory.get(address + BigInt(i)) ?? 0); }
        return n;
    }

    stopReply(tid, signal, event) {
        const thread = this.threads.get(tid);
        let regs = '';
        for (let r = 0; r <= 0x20; r++) { regs += `${r.toString(16).padStart(2, '0')}:${hex64(thread.regs[r])};`; }
        const tids = [...this.threads.keys()].map((t) => t.toString(16)).join(',');
        const exception = event && event.kind === 'brk' ? 'metype:6;mecount:2;medata:1;medata:0;'
            : event && event.kind === 'signal' ? `metype:5;mecount:2;medata:10003;medata:${signal.toString(16)};` : '';
        return `T${signal.toString(16).padStart(2, '0')}thread:${tid.toString(16)};threads:${tids};${regs}${exception}`;
    }

    stopAt(event) {
        if (event.kind === 'exit') {
            this.attached = false;
            return `W${event.code.toString(16).padStart(2, '0')}`;
        }
        const thread = this.threads.get(event.tid);
        thread.regs[0x20] = event.pc;
        if (event.kind === 'brk' && !event.again) {
            thread.regs[0] = event.x0 ?? 0n;
            thread.regs[1] = event.x1 ?? 0n;
            thread.regs[16] = event.x16 ?? 0n;
        }
        thread.stop = event;
        this.current = event.tid;
        const signal = event.kind === 'brk' ? 5 : event.kind === 'fault' ? event.code : event.kind === 'other' ? 0 : event.sig;
        return this.stopReply(event.tid, signal, event);
    }

    /// `actions`: tid → { step, sig }; `fallback`: the action of every other thread, or null (they stay suspended).
    resume(actions, fallback) {
        let stepper = null;
        for (const [tid, thread] of this.threads) {
            const action = actions.get(tid) ?? fallback;
            const stop = thread.stop;
            thread.stop = null;
            if (stop) {
                if (stop.kind === 'signal' && action && action.sig) { this.delivered.push({ tid, sig: action.sig }); }
                if ((stop.kind === 'brk' && thread.regs[0x20] === stop.pc) || stop.kind === 'fault') {
                    this.events.unshift({ ...stop, again: true });
                }
            }
            thread.suspended = !action;
            if (action && action.step) { stepper = tid; }
        }
        if ([...this.threads.values()].some((thread) => thread.suspended)) { this.leftSuspended++; }
        if (stepper !== null) {
            this.steps++;
            const again = this.events.findIndex((event) => event.again && event.tid === stepper);
            if (again >= 0) { return this.stopAt(this.events.splice(again, 1)[0]); }
            const thread = this.threads.get(stepper);
            thread.regs[0x20] += 4n;
            thread.stop = { kind: 'step', pc: thread.regs[0x20] };
            this.current = stepper;
            return this.stopReply(stepper, 5, null);
        }
        const running = [...this.threads].filter(([, thread]) => !thread.suspended).map(([tid]) => tid);
        if (running.length === 0) { throw new Error('every thread is stopped and none steps: no reply would ever come'); }
        const next = this.events.findIndex((event) => event.kind === 'exit' || running.includes(event.tid));
        if (next < 0) { throw new Idle(); }
        return this.stopAt(this.events.splice(next, 1)[0]);
    }

    send(packet) {
        this.packets.push(packet);
        let m;
        if ((m = /^vAttach;([0-9a-f]+)$/.exec(packet))) {
            if (parseInt(m[1], 16) !== PID) { return 'E01'; }
            this.attached = true;
            const main = this.threads.get(MAIN);
            main.stop = { kind: 'signal', sig: 0x11, pc: main.regs[0x20] };
            return this.stopReply(MAIN, 0x11, main.stop);
        }
        if (!this.attached || this.detached) { return 'E25'; }
        if (this.silent && /^(c|C|vCont)/.test(packet)) { return ''; }
        if (packet === 'D') {
            this.detached = true;
            return 'OK';
        }
        if (packet === 'c') { return this.resume(new Map(), { step: false, sig: 0 }); }
        if ((m = /^C([0-9a-f]{2})$/.exec(packet))) {
            return this.resume(new Map([[this.current, { step: false, sig: parseInt(m[1], 16) }]]), { step: false, sig: 0 });
        }
        if ((m = /^[sS]([0-9a-f]{2})?$/.exec(packet))) {
            return this.resume(new Map([[this.current, { step: true, sig: m[1] ? parseInt(m[1], 16) : 0 }]]), null);
        }
        if (packet.startsWith('vCont;')) {
            const actions = new Map();
            let fallback = null;
            for (const part of packet.slice(6).split(';')) {
                const a = /^([cCsS])([0-9a-f]{2})?(?::([0-9a-f]+))?$/.exec(part);
                if (!a) { return 'E16'; }
                const action = { step: a[1] === 's' || a[1] === 'S', sig: a[2] ? parseInt(a[2], 16) : 0 };
                if (a[3]) { actions.set(parseInt(a[3], 16), action); } else { fallback = action; }
            }
            return this.resume(actions, fallback);
        }
        if ((m = /^m([0-9a-f]+),([0-9a-f]+)$/.exec(packet))) {
            const address = BigInt(`0x${m[1]}`);
            let out = '';
            for (let i = 0; i < parseInt(m[2], 16); i++) {
                const a = address + BigInt(i);
                const byte = this.memory.get(a) ?? (NOP >>> (8 * Number(a & 3n))) & 0xff;
                out += byte.toString(16).padStart(2, '0');
            }
            return out;
        }
        if ((m = /^M([0-9a-f]+),([0-9a-f]+):([0-9a-f]*)$/.exec(packet))) {
            const address = BigInt(`0x${m[1]}`);
            for (let i = 0; i < parseInt(m[2], 16); i++) {
                this.memory.set(address + BigInt(i), parseInt(m[3].substr(i * 2, 2), 16));
            }
            this.memoryWrites.push({ address, value: fromLE(m[3]) });
            return 'OK';
        }
        if ((m = /^P([0-9a-f]+)=([0-9a-f]{16});thread:([0-9a-f]+);$/.exec(packet))) {
            const tid = parseInt(m[3], 16);
            const thread = this.threads.get(tid);
            if (!thread) { return 'E15'; }
            const reg = parseInt(m[1], 16);
            thread.regs[reg] = fromLE(m[2]);
            this.regWrites.push({ tid, reg, value: thread.regs[reg] });
            return 'OK';
        }
        if (/^_M[0-9a-f]+,rx$/.test(packet)) { return '2c0000000'; }
        return '';
    }
}

function run(script, server) {
    const logs = [];
    const context = vm.createContext({
        get_pid: () => PID,
        send_command: (packet) => server.send(packet),
        prepare_memory_region: (address, size) => {
            server.prepared.push({ address, size });
            return 'OK';
        },
        log: (line) => logs.push(String(line)),
    });
    let idle = false;
    try {
        vm.runInContext(script, context, { timeout: 60000 });
    } catch (error) {
        if (!(error instanceof Idle)) { throw error; }
        idle = true;
    }
    return { logs, idle };
}

function report(server) {
    const raw = server.word(REPORT_ADDR);
    if (raw === 0n) { return null; }
    const byte = (shift) => Number((raw >> BigInt(shift)) & 0xffn);
    return {
        raw, tag: byte(56), reason: byte(48), cause: byte(40), lastSignal: byte(32),
        signals: Number((raw >> 16n) & 0xffffn), continued: byte(8), prepared: byte(0),
        summary: execFileSync(tool, ['report', raw.toString(16)], { encoding: 'utf8' }).trim(),
    };
}

const own = scriptFor('qemu', REPORT_ADDR, PID);
const pc = (n) => 0x1a0000000n + BigInt(n) * 0x100n;
const qemuBrk = { tid: QEMU, kind: 'brk', imm: 0x69, pc: 0x1b0000000n, x0: 0x2c8000000n, x1: 0x8000000n };

const scenarios = [
    {
        name: 'signals go back to their thread and every thread keeps running; then QEMU\'s brk #0x69 is served',
        events: [{ tid: WORKER, kind: 'signal', sig: 13, pc: pc(1) }, { tid: MAIN, kind: 'signal', sig: 30, pc: pc(2) }, qemuBrk],
        check(s, r, out, expect) {
            expect('SIGPIPE went to the worker, SIGUSR1 to the main thread (which ran)',
                   JSON.stringify(s.delivered) === JSON.stringify([{ tid: WORKER, sig: 13 }, { tid: MAIN, sig: 30 }]), JSON.stringify(s.delivered));
            expect('the region was prepared', s.prepared.length === 1 && s.prepared[0].address === 0x2c8000000n && s.prepared[0].size === 0x8000000n);
            expect('QEMU\'s thread got the region in x0 and resumes after the brk',
                   s.threads.get(QEMU).regs[0] === 0x2c8000000n && s.threads.get(QEMU).regs[0x20] === 0x1b0000004n);
            expect('only the report was written into the app, at the detach', s.memoryWrites.length === 1
                   && s.memoryWrites[0].address === REPORT_ADDR && s.packets.indexOf('D') === s.packets.findIndex((p) => p.startsWith('M')) + 1,
                   s.packets.filter((p) => /^[MD]/.test(p)).join(' '));
            expect('detached', s.detached && !out.idle);
            expect('report: QEMU ready, 2 signals (last 30), 1 region', r && r.tag === 0xc1 && r.reason === 1 && r.signals === 2
                   && r.lastSignal === 30 && r.prepared === 1 && r.continued === 0, r && r.summary);
            expect('the app logs it by name', r && r.summary.includes("QEMU's code buffer prepared") && r.summary.includes('SIGUSR1 (30)'), r && r.summary);
        },
    },
    {
        name: 'SIGSTOP and an exception without a signal are continued without handing anything back',
        events: [{ tid: MAIN, kind: 'signal', sig: 0x11, pc: pc(1) }, { tid: WORKER, kind: 'other', pc: pc(2) }, qemuBrk],
        check(s, r, out, expect) {
            expect('nothing delivered', s.delivered.length === 0, JSON.stringify(s.delivered));
            expect('report: 2 stops continued, QEMU ready', r && r.reason === 1 && r.continued === 2 && r.signals === 0, r && r.summary);
        },
    },
    {
        name: 'EXC_BAD_ACCESS: detach so the app crashes normally instead of faulting forever under the debugger',
        events: [{ tid: MAIN, kind: 'fault', code: 0x91, pc: pc(1) }],
        check(s, r, out, expect) {
            expect('detached at the first fault', s.detached && s.packets.filter((p) => /^(c|vCont|C)/.test(p)).length === 1, s.packets.join(' '));
            expect('report: fault 0x91', r && r.reason === 4 && r.cause === 0x91 && r.summary.includes('EXC_BAD_ACCESS'), r && r.summary);
        },
    },
    {
        name: 'Cityiscoding\'s own calls: "which script" (x16 = 2), then detach (x16 = 0)',
        events: [{ tid: MAIN, kind: 'brk', imm: 0xf00d, x16: 2n, pc: pc(1) }, { tid: MAIN, kind: 'brk', imm: 0xf00d, x16: 0n, pc: pc(2) }],
        check(s, r, out, expect) {
            expect('x0 = 0x3012F00D answered the probe', s.regWrites.some((w) => w.tid === MAIN && w.reg === 0 && w.value === 0x3012f00dn));
            expect('both brks were stepped over by pc + 4', s.regWrites.filter((w) => w.reg === 0x20).map((w) => w.value).join() === [pc(1) + 4n, pc(2) + 4n].join());
            expect('report: the app asked', s.detached && r && r.reason === 2, r && r.summary);
        },
    },
    {
        name: 'a stop that keeps coming back at the same place ends the attach',
        events: Array.from({ length: 60 }, () => ({ tid: WORKER, kind: 'signal', sig: 14, pc: pc(1) })),
        check(s, r, out, expect) {
            expect('50 handed back, then detached', s.delivered.length === 50 && s.detached, String(s.delivered.length));
            expect('report: same stop, SIGALRM', r && r.reason === 6 && r.cause === 14 && r.summary.includes('SIGALRM'), r && r.summary);
        },
    },
    {
        name: 'a signal storm ends the attach after 2000 stops',
        events: Array.from({ length: 2100 }, (_, i) => ({ tid: WORKER, kind: 'signal', sig: 14, pc: pc(i + 1) })),
        check(s, r, out, expect) {
            expect('2000 handed back, then detached', s.delivered.length === 2000 && s.detached, String(s.delivered.length));
            expect('report: too many stops', r && r.reason === 5 && r.signals === 2000, r && r.summary);
        },
    },
    {
        name: 'a trap in the app (brk #1): detach so it crashes normally',
        events: [{ tid: MAIN, kind: 'brk', imm: 1, pc: pc(1) }],
        check(s, r, out, expect) {
            expect('report: trap, brk #1', s.detached && r && r.reason === 3 && r.cause === 1, r && r.summary);
        },
    },
    {
        name: 'the app exits while attached',
        events: [{ kind: 'exit', code: 0 }],
        check(s, r, out, expect) {
            expect('the script ends without a detach', !s.detached && out.logs.some((line) => line.includes('process ended')), out.logs.join(' | '));
        },
    },
    {
        name: 'debugserver stops answering',
        events: [],
        options: { silent: true },
        check(s, r, out, expect) {
            expect('report: no answer, after 3 tries', s.detached && r && r.reason === 7
                   && s.packets.filter((p) => p === 'c').length === 3, s.packets.join(' '));
        },
    },
    {
        name: 'nothing stops after the attach: the script waits while every thread runs',
        events: [],
        check(s, r, out, expect) {
            expect('waiting, still attached, nothing written into the app', out.idle && !s.detached && s.memoryWrites.length === 0);
        },
    },
    {
        name: 'a relaunch (no report address): nothing is written into the app, QEMU is still served',
        script: () => scriptFor('qemu', 0n, 0),
        events: [qemuBrk],
        check(s, r, out, expect) {
            expect('no memory written', s.memoryWrites.length === 0);
            expect('prepared and detached', s.prepared.length === 1 && s.detached);
        },
    },
    {
        name: 'the right process but no report address: nothing is written into the app',
        script: () => scriptFor('qemu', 0n, PID),
        events: [qemuBrk],
        check(s, r, out, expect) {
            expect('no memory written', s.memoryWrites.length === 0);
            expect('prepared and detached', s.prepared.length === 1 && s.detached);
        },
    },
    {
        name: 'another process than the one that asked: no report',
        script: () => scriptFor('qemu', REPORT_ADDR, PID + 1),
        events: [qemuBrk],
        check(s, r, out, expect) {
            expect('no memory written', s.memoryWrites.length === 0);
            expect('prepared and detached', s.prepared.length === 1 && s.detached);
        },
    },
    {
        name: 'a request with no VM start waiting: attach, then detach at once',
        script: () => scriptFor('attach-only', REPORT_ADDR, PID),
        firstAfterAttach: 'D',
        events: [qemuBrk],
        check(s, r, out, expect) {
            expect('vAttach then D, nothing else', JSON.stringify(s.packets) === JSON.stringify([`vAttach;${PID.toString(16)}`, 'D']), s.packets.join(' '));
            expect('detached, nothing written, nothing prepared', s.detached && !out.idle && s.memoryWrites.length === 0 && s.prepared.length === 0);
        },
    },
];

let failures = 0;
for (const scenario of scenarios) {
    const server = new FakeDebugserver(scenario.events, scenario.options);
    const problems = [];
    const expect = (what, ok, detail) => {
        if (!ok) { problems.push(detail ? `${what} (${String(detail).slice(0, 200)})` : what); }
    };
    try {
        const out = run(scenario.script ? scenario.script() : own, server);
        const stepPacket = (p) => /^[sS]/.test(p) || (p.startsWith('vCont;') && p.slice(6).split(';').some((a) => /^[sS]/.test(a)));
        expect('never a single step', server.steps === 0 && !server.packets.some(stepPacket), `${server.steps} step(s)`);
        expect('never a thread left stopped', server.leftSuspended === 0, `${server.leftSuspended} time(s)`);
        const attach = server.packets.findIndex((p) => p.startsWith('vAttach;'));
        const next = server.packets[attach + 1];
        const wanted = scenario.firstAfterAttach ?? 'c';
        expect(`the packet right after vAttach is ${wanted} (the app stays stopped until then)`,
               attach === 0 && next === wanted, server.packets.slice(0, 3).join(" "));
        scenario.check(server, report(server), out, expect);
    } catch (error) {
        problems.push(`script failed: ${error.message}`);
    }
    if (problems.length > 0) {
        failures++;
        console.log(`FAIL ${scenario.name}\n  - ${problems.join('\n  - ')}`);
    } else {
        console.log(`ok   ${scenario.name}`);
    }
}
if (failures > 0) {
    console.log(`${failures} of ${scenarios.length} scenario(s) failed`);
    process.exit(1);
}
console.log(`all ${scenarios.length} scenarios passed`);
