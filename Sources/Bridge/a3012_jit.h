#ifndef A3012_JIT_H
#define A3012_JIT_H

#include <stddef.h>
#include <stdint.h>

/// StikDebug "universal" JIT call (brk #0xf00d, x16 = 2): the attached script reads `len` bytes of JavaScript at
/// `script` and evaluates it. Returns x0 as the script left it. Only call while a debugger script is attached
/// (P_TRACED), from a thread that may block: a debugger stops every thread of the app at a brk, and one without a
/// script leaves them stopped.
uint64_t a3012_jit26_send_script(const char *script, size_t len);

/// Universal JIT call (brk #0xf00d, x16 = 0, StikJIT INTEGRATION.md "JIT26Detach"): the attached script detaches.
/// Same conditions as `a3012_jit26_send_script`.
void a3012_jit26_detach(void);

/// 1 while a debugger is attached to this process (P_TRACED), else 0. Checked on the calling thread right before
/// one of the calls above: without a debugger their `brk` goes to the kernel as SIGTRAP and ends the app.
int a3012_jit_traced(void);

/// Cityiscoding's own StikDebug script writes what it did during the attach here (an `M` packet) right before it
/// detaches, while the app is stopped at a brk anyway: why it detached and how many signals it handed back (layout:
/// `StikDebugJITScript.Report`). Read once, then cleared. Nothing is written into the app between the attach and the
/// first continue (see StikDebugJITScript).
uint64_t a3012_jit_report_address(void);
uint64_t a3012_jit_report_take(void);

#endif
