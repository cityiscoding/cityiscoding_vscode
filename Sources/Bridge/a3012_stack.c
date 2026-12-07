#include "a3012_stack.h"
#include <stdio.h>
#include <string.h>

#if defined(__APPLE__) && defined(__aarch64__)
#include <dlfcn.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdint.h>

static mach_port_t main_thread = MACH_PORT_NULL;

void a3012_stack_note_main_thread(void) {
    if (pthread_main_np()) main_thread = pthread_mach_thread_np(pthread_self());
}

/// Return addresses saved by arm64e system code carry a pointer signature above the address bits.
static uintptr_t strip(uint64_t value) { return (uintptr_t)(value & 0x0000007FFFFFFFFFULL); }

/// Reads 16 bytes without faulting on a bad frame pointer.
static int read_frame(uintptr_t fp, uint64_t pair[2]) {
    vm_size_t got = 0;
    if (fp == 0 || (fp & 7) != 0) return 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)fp, 16, (vm_address_t)(uintptr_t)pair, &got);
    return kr == KERN_SUCCESS && got == 16;
}

int a3012_stack_main(char *out, size_t size) {
    if (!out || size == 0) return 0;
    out[0] = 0;
    if (main_thread == MACH_PORT_NULL || main_thread == mach_thread_self()) return 0;
    enum { MAX_FRAMES = 48 };
    uintptr_t frames[MAX_FRAMES];
    int count = 0;
    if (thread_suspend(main_thread) != KERN_SUCCESS) return 0;
    arm_thread_state64_t state;
    mach_msg_type_number_t state_count = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(main_thread, ARM_THREAD_STATE64, (thread_state_t)&state, &state_count) == KERN_SUCCESS) {
        frames[count++] = strip(arm_thread_state64_get_pc(state));
        frames[count++] = strip(arm_thread_state64_get_lr(state));
        uintptr_t fp = strip(arm_thread_state64_get_fp(state));
        uint64_t pair[2];
        while (count < MAX_FRAMES && read_frame(fp, pair)) {
            uintptr_t ret = strip(pair[1]);
            if (ret == 0) break;
            frames[count++] = ret;
            uintptr_t next = strip(pair[0]);
            if (next <= fp) break;
            fp = next;
        }
    }
    thread_resume(main_thread);

    size_t used = 0;
    for (int i = 0; i < count && used + 1 < size; i++) {
        Dl_info info;
        const char *image = "?";
        const char *symbol = "";
        uintptr_t offset = frames[i];
        if (dladdr((const void *)frames[i], &info) && info.dli_fname) {
            const char *slash = strrchr(info.dli_fname, '/');
            image = slash ? slash + 1 : info.dli_fname;
            offset = frames[i] - (uintptr_t)info.dli_fbase;
            if (info.dli_sname) symbol = info.dli_sname;
        }
        // Symbols cut to 28 characters: the log redacts longer unbroken runs.
        int n = snprintf(out + used, size - used, "%s#%d %s+0x%lx %.28s", i ? " | " : "", i, image,
                         (unsigned long)offset, symbol);
        if (n < 0) break;
        used += (size_t)n;
        if (used >= size) { out[size - 1] = 0; break; }
    }
    return count;
}

#else

void a3012_stack_note_main_thread(void) {}

int a3012_stack_main(char *out, size_t size) {
    if (out && size) out[0] = 0;
    return 0;
}

#endif
