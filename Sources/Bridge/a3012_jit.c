#include "a3012_jit.h"

#if defined(__arm64__) || defined(__aarch64__)
__attribute__((noinline, naked))
uint64_t a3012_jit26_send_script(const char *script, size_t len) {
    __asm__("mov x16, #2\n"
            "brk #0xf00d\n"
            "ret");
}
#else
uint64_t a3012_jit26_send_script(const char *script, size_t len) {
    (void)script;
    (void)len;
    return 0;
}
#endif
