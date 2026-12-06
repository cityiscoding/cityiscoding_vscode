#include "a3012_jit.h"

#if defined(__APPLE__)
#include <sys/types.h>
#include <sys/sysctl.h>
#include <unistd.h>

int a3012_jit_traced(void) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    info.kp_proc.p_flag = 0;
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) {
        return 0;
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}
#else
int a3012_jit_traced(void) {
    return 0;
}
#endif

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
