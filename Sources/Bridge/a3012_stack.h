#ifndef A3012_STACK_H
#define A3012_STACK_H

#include <stddef.h>

/// Call once on the main thread: remembers it for `a3012_stack_main`.
void a3012_stack_note_main_thread(void);

/// The main thread's stack, one frame per line ("image+0xoffset symbol"), written into `out` (NUL-terminated).
/// The main thread is suspended only while its registers and frame records are copied; names are looked up after it
/// runs again (dladdr takes dyld's lock, which the stuck thread may hold). Returns the number of frames, 0 when the
/// main thread is unknown or this is not Darwin.
int a3012_stack_main(char *out, size_t size);

#endif
