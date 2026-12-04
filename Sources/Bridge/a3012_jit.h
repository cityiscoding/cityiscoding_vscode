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

/// Cityiscoding's own StikDebug script writes the nonce of the request it answers here right after it attaches
/// (an `M` packet while the app is stopped) and clears it before it detaches. The app reads it to know which script
/// is attached without executing a brk.
uint64_t a3012_jit_marker_address(void);
uint64_t a3012_jit_marker_read(void);
void a3012_jit_marker_clear(void);

/// The same script writes what it did during the attach here (an `M` packet) right before it detaches: why it
/// detached and how many signals it handed back (layout: `StikDebugJITScript.Report`). Read once, then cleared.
uint64_t a3012_jit_report_address(void);
uint64_t a3012_jit_report_take(void);

#endif
