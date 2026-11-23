// Thin, pure-C facade over the iSH kernel (usermode x86 emulator + Linux syscall
// translation) so Swift can run Alpine Linux processes on pseudo-terminals.
#ifndef A3012_BRIDGE_H
#define A3012_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// New output is available for a3012_session_read. Coalesced: fires again only after the
/// pending bytes were drained. Called from emulator threads; must not block.
typedef void (*a3012_ready_fn)(void *ctx);

/// The session's top-level process exited. `status` is wait(2)-style: (exit code << 8) | signal.
typedef void (*a3012_done_fn)(void *ctx, int status);

/// Unrecoverable emulator error. The offending emulated thread is terminated afterwards.
typedef void (*a3012_fatal_fn)(const char *message);

/// Boots the kernel once. `root_dir` holds the fakefs (`data/` + `meta.db`). Returns 0 or a negative errno.
int a3012_boot(const char *root_dir, const char *tmp_dir, a3012_fatal_fn fatal);

/// Mounts a host directory (read/write) at `guest_point` inside the guest.
int a3012_mount_host_dir(const char *host_dir, const char *guest_point);

/// Starts `program` on a new pty. argv/envp are NULL-terminated. Returns a session id >= 1 or a negative errno.
int a3012_session_start(const char *program, const char *const *argv, const char *const *envp,
                        const char *cwd, int cols, int rows,
                        a3012_ready_fn ready, a3012_done_fn done, void *ctx);

/// Copies up to `cap` pending output bytes. Returns the number copied (0 when drained).
size_t a3012_session_read(int session, uint8_t *buf, size_t cap);

/// Types bytes into the session's terminal (keyboard input).
void a3012_session_write(int session, const uint8_t *bytes, size_t length);

void a3012_session_resize(int session, int cols, int rows);

/// Sends a signal (e.g. 9 = SIGKILL, 2 = SIGINT) to the session's process group.
void a3012_session_signal(int session, int sig);

/// Hangs up the terminal (like closing a terminal window).
void a3012_session_hangup(int session);

/// Releases host-side resources once the session has exited and been drained.
void a3012_session_release(int session);

#ifdef __cplusplus
}
#endif

#endif
