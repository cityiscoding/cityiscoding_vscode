#ifndef A3012_JIT_H
#define A3012_JIT_H

#include <stddef.h>
#include <stdint.h>

/// StikDebug "universal" JIT call (brk #0xf00d, x16 = 2): the attached script reads `len` bytes of JavaScript at
/// `script` and evaluates it. Returns x0 as the script left it. Only call while a debugger script is attached
/// (P_TRACED), from a thread that may block: without a script the brk stops the process.
uint64_t a3012_jit26_send_script(const char *script, size_t len);

#endif
