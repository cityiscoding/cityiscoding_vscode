#include "a3012_jit.h"

/// Written only by the debugger (Cityiscoding's script), read by the app.
static volatile uint64_t a3012_jit_script_marker = 0;

uint64_t a3012_jit_marker_address(void) {
    return (uint64_t)(uintptr_t)&a3012_jit_script_marker;
}

uint64_t a3012_jit_marker_read(void) {
    return __atomic_load_n(&a3012_jit_script_marker, __ATOMIC_SEQ_CST);
}

void a3012_jit_marker_clear(void) {
    __atomic_store_n(&a3012_jit_script_marker, 0, __ATOMIC_SEQ_CST);
}

/// Written only by the debugger (Cityiscoding's script, right before it detaches), taken by the app.
static volatile uint64_t a3012_jit_script_report = 0;

uint64_t a3012_jit_report_address(void) {
    return (uint64_t)(uintptr_t)&a3012_jit_script_report;
}

uint64_t a3012_jit_report_take(void) {
    return __atomic_exchange_n(&a3012_jit_script_report, 0, __ATOMIC_SEQ_CST);
}

#if defined(__arm64__) || defined(__aarch64__)
__attribute__((noinline, naked))
uint64_t a3012_jit26_send_script(const char *script, size_t len) {
    __asm__("mov x16, #2\n"
            "brk #0xf00d\n"
            "ret");
}

__attribute__((noinline, naked))
void a3012_jit26_detach(void) {
    __asm__("mov x16, #0\n"
            "brk #0xf00d\n"
            "ret");
}
#else
uint64_t a3012_jit26_send_script(const char *script, size_t len) {
    (void)script;
    (void)len;
    return 0;
}

void a3012_jit26_detach(void) {}
#endif
