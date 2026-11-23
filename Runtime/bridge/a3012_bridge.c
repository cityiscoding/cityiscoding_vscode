// Bridge between the 3012 app and the iSH kernel. Compiled inside iSH's meson build
// (see Runtime/scripts/build-runtime.sh) so it shares the exact same compile flags.
#include <errno.h>
#include <limits.h>
#include <netdb.h>
#include <pthread.h>
#include <resolv.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "fs/devices.h"
#include "fs/fd.h"
#include "fs/path.h"
#include "fs/real.h"
#include "fs/sock.h"
#include "fs/tty.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/init.h"
#include "kernel/signal.h"
#include "kernel/task.h"
#include "a3012_bridge.h"

extern void (*die_handler)(const char *msg);

#define MAX_SESSIONS 64
#define MAX_PENDING (256 * 1024)

struct session {
    int id;
    pid_t_ pid;
    struct tty *tty;
    pthread_mutex_t mu;
    pthread_cond_t drained;
    uint8_t *buf;
    size_t len, cap;
    bool notified;
    bool exited;
    a3012_ready_fn ready;
    a3012_done_fn done;
    void *ctx;
};

static pthread_mutex_t g_start_mu = PTHREAD_MUTEX_INITIALIZER;  // serializes kernel-side setup
static pthread_mutex_t g_table_mu = PTHREAD_MUTEX_INITIALIZER;  // table only; never held across kernel calls
static struct session *g_sessions[MAX_SESSIONS + 1];
static bool g_booted;
static a3012_fatal_fn g_fatal;
static __thread bool t_in_input;
static __thread struct session *t_pending;

// ---------------------------------------------------------------- tty drivers

static int pty_init(struct tty *tty) {
    tty->data = t_pending;  // called with ttys_lock held
    return 0;
}

static int pty_write(struct tty *tty, const void *data, size_t len, bool blocking) {
    (void) blocking;
    struct session *s = tty->data;
    if (s == NULL)
        return (int) len;
    pthread_mutex_lock(&s->mu);
    if (!t_in_input && s->len > MAX_PENDING) {
        // soft backpressure: never wait long, a stuck consumer must not deadlock the kernel
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 200 * 1000 * 1000;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_cond_timedwait(&s->drained, &s->mu, &ts);
    }
    if (s->len + len > s->cap) {
        size_t ncap = s->cap ? s->cap : 4096;
        while (ncap < s->len + len)
            ncap *= 2;
        uint8_t *nb = realloc(s->buf, ncap);
        if (nb == NULL) {
            pthread_mutex_unlock(&s->mu);
            return (int) len;
        }
        s->buf = nb;
        s->cap = ncap;
    }
    memcpy(s->buf + s->len, data, len);
    s->len += len;
    bool fire = !s->notified;
    s->notified = true;
    pthread_mutex_unlock(&s->mu);
    if (fire && s->ready != NULL)
        s->ready(s->ctx);
    return (int) len;
}

static void pty_cleanup(struct tty *tty) {
    tty->data = NULL;
}

static struct tty_driver_ops pty_ops = {.init = pty_init, .write = pty_write, .cleanup = pty_cleanup};
static struct tty_driver pty_driver = {.ops = &pty_ops};

static int console_write(struct tty *tty, const void *data, size_t len, bool blocking) {
    (void) tty; (void) data; (void) blocking;
    return (int) len;  // init's console output is discarded
}
static struct tty_driver_ops console_ops = {.write = console_write};
DEFINE_TTY_DRIVER(console_driver, &console_ops, TTY_CONSOLE_MAJOR, 64);

// ---------------------------------------------------------------- helpers

static struct session *session_get(int id) {
    if (id < 1 || id > MAX_SESSIONS)
        return NULL;
    pthread_mutex_lock(&g_table_mu);
    struct session *s = g_sessions[id];
    pthread_mutex_unlock(&g_table_mu);
    return s;
}

static void enter_kernel(void) {
    lock(&pids_lock);
    struct task *init = pid_get_task(1);
    unlock(&pids_lock);
    if (init != NULL)
        current = init;
}

static void exit_hook_fn(struct task *task, int code) {
    // pids_lock is held by the caller. Only interested in children of init (session leaders).
    if (task->parent == NULL || task->parent->parent != NULL)
        return;
    struct session *found = NULL;
    pthread_mutex_lock(&g_table_mu);
    for (int i = 1; i <= MAX_SESSIONS; i++) {
        if (g_sessions[i] != NULL && g_sessions[i]->pid == task->pid && !g_sessions[i]->exited) {
            found = g_sessions[i];
            break;
        }
    }
    pthread_mutex_unlock(&g_table_mu);
    if (found == NULL)
        return;
    pthread_mutex_lock(&found->mu);
    found->exited = true;
    pthread_cond_broadcast(&found->drained);
    pthread_mutex_unlock(&found->mu);
    if (found->done != NULL)
        found->done(found->ctx, code);
}

static void die_handler_fn(const char *msg) {
    if (g_fatal != NULL)
        g_fatal(msg);
    // Terminate only the offending emulated thread instead of aborting the whole app.
    pthread_exit(NULL);
}

static char *pack_strings(const char *const *v, size_t *count) {
    size_t total = 1, n = 0;
    for (; v != NULL && v[n] != NULL; n++)
        total += strlen(v[n]) + 1;
    char *out = calloc(total + 1, 1), *p = out;
    for (size_t i = 0; i < n; i++) {
        size_t l = strlen(v[i]) + 1;
        memcpy(p, v[i], l);
        p += l;
    }
    *count = n;
    return out;
}

static void configure_dns(void) {
    char text[2048] = "";
#ifdef __APPLE__
    struct __res_state res;
    memset(&res, 0, sizeof(res));  // res_ninit() frees ext state found in a non-zeroed struct
    if (res_ninit(&res) == 0) {
        union res_sockaddr_union servers[8];
        int n = res_getservers(&res, servers, 8);
        for (int i = 0; i < n; i++) {
            char host[NI_MAXHOST];
            if (servers[i].sin.sin_len == 0)
                continue;
            if (getnameinfo((struct sockaddr *) &servers[i].sin, servers[i].sin.sin_len, host, sizeof(host),
                            NULL, 0, NI_NUMERICHOST) == 0) {
                strncat(text, "nameserver ", sizeof(text) - strlen(text) - 1);
                strncat(text, host, sizeof(text) - strlen(text) - 1);
                strncat(text, "\n", sizeof(text) - strlen(text) - 1);
            }
        }
        res_nclose(&res);
    }
#endif
    if (text[0] == '\0')
        strcpy(text, "nameserver 1.1.1.1\nnameserver 8.8.8.8\n");
    struct fd *fd = generic_open("/etc/resolv.conf", O_WRONLY_ | O_CREAT_ | O_TRUNC_, 0666);
    if (!IS_ERR(fd)) {
        fd->ops->write(fd, text, strlen(text));
        fd_close(fd);
    }
}

// ---------------------------------------------------------------- public API

int a3012_boot(const char *root_dir, const char *tmp_dir, a3012_fatal_fn fatal) {
    pthread_mutex_lock(&g_start_mu);
    if (g_booted) {
        pthread_mutex_unlock(&g_start_mu);
        return 0;
    }
    g_fatal = fatal;
    char data[PATH_MAX];
    snprintf(data, sizeof(data), "%s/data", root_dir);
    int err = mount_root(&fakefs, data);
    if (err < 0)
        goto out;
    err = become_first_process();
    if (err < 0)
        goto out;
    create_some_device_nodes();
    generic_setattrat(AT_PWD, "/", (struct attr) {.type = attr_mode, .mode = 0755}, false);
    do_mount(&procfs, "proc", "/proc", "", 0);
    do_mount(&devptsfs, "devpts", "/dev/pts", "", 0);
    configure_dns();

    exit_hook = exit_hook_fn;
    die_handler = die_handler_fn;
    static char sock_prefix[PATH_MAX];
    snprintf(sock_prefix, sizeof(sock_prefix), "%s/ishsock", tmp_dir);
    sock_tmp_prefix = sock_prefix;

    tty_drivers[TTY_CONSOLE_MAJOR] = &console_driver;
    set_console_device(TTY_CONSOLE_MAJOR, 1);
    err = create_stdio("/dev/console", TTY_CONSOLE_MAJOR, 1);
    if (err < 0)
        goto out;
    static const char init_argv[] = "/sbin/init\0";
    err = do_execve("/sbin/init", 1, init_argv, "TERM=xterm-256color\0");
    if (err < 0)
        goto out;
    task_start(current);
    g_booted = true;
    err = 0;
out:
    pthread_mutex_unlock(&g_start_mu);
    return err;
}

int a3012_mount_host_dir(const char *host_dir, const char *guest_point) {
    if (!g_booted)
        return -ENODEV;
    char real[PATH_MAX];
    if (realpath(host_dir, real) == NULL)
        return -errno;
    pthread_mutex_lock(&g_start_mu);
    enter_kernel();
    generic_mkdirat(AT_PWD, guest_point, 0755);
    int err = do_mount(&realfs, real, guest_point, "", 0);
    pthread_mutex_unlock(&g_start_mu);
    return err;
}

int a3012_session_start(const char *program, const char *const *argv, const char *const *envp,
                        const char *cwd, int cols, int rows,
                        a3012_ready_fn ready, a3012_done_fn done, void *ctx) {
    if (!g_booted)
        return -ENODEV;
    pthread_mutex_lock(&g_start_mu);
    struct session *s = calloc(1, sizeof(*s));
    pthread_mutex_init(&s->mu, NULL);
    pthread_cond_init(&s->drained, NULL);
    s->ready = ready;
    s->done = done;
    s->ctx = ctx;

    int slot = 0;
    pthread_mutex_lock(&g_table_mu);
    for (int i = 1; i <= MAX_SESSIONS; i++) {
        if (g_sessions[i] == NULL) {
            slot = i;
            break;
        }
    }
    if (slot != 0) {
        s->id = slot;
        g_sessions[slot] = s;
    }
    pthread_mutex_unlock(&g_table_mu);
    if (slot == 0) {
        free(s);
        pthread_mutex_unlock(&g_start_mu);
        return -EMFILE;
    }

    size_t argc = 0, envc = 0;
    char *argv_packed = pack_strings(argv, &argc);
    char *env_packed = pack_strings(envp, &envc);

    enter_kernel();
    int err = become_new_init_child();
    if (err < 0)
        goto fail;
    if (cwd != NULL && cwd[0] != '\0') {
        struct fd *pwd = generic_open(cwd, O_RDONLY_, 0);
        if (!IS_ERR(pwd))
            fs_chdir(current->fs, pwd);
    }
    t_pending = s;
    struct tty *tty = pty_open_fake(&pty_driver);
    t_pending = NULL;
    if (IS_ERR(tty)) {
        err = (int) PTR_ERR(tty);
        goto fail;
    }
    s->tty = tty;
    lock(&tty->lock);
    tty_set_winsize(tty, (struct winsize_) {.col = cols, .row = rows});
    unlock(&tty->lock);
    char path[64];
    snprintf(path, sizeof(path), "/dev/pts/%d", tty->num);
    err = create_stdio(path, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
    if (err < 0)
        goto fail;
    err = do_execve(program, argc, argv_packed, env_packed);
    if (err < 0)
        goto fail;
    pthread_mutex_lock(&g_table_mu);
    s->pid = current->pid;
    pthread_mutex_unlock(&g_table_mu);
    task_start(current);
    enter_kernel();
    free(argv_packed);
    free(env_packed);
    pthread_mutex_unlock(&g_start_mu);
    return s->id;

fail:
    pthread_mutex_lock(&g_table_mu);
    g_sessions[s->id] = NULL;
    pthread_mutex_unlock(&g_table_mu);
    free(argv_packed);
    free(env_packed);
    enter_kernel();
    pthread_mutex_unlock(&g_start_mu);
    return err < 0 ? err : -EIO;
}

size_t a3012_session_read(int id, uint8_t *buf, size_t cap) {
    struct session *s = session_get(id);
    if (s == NULL)
        return 0;
    pthread_mutex_lock(&s->mu);
    size_t n = s->len < cap ? s->len : cap;
    if (n > 0) {
        memcpy(buf, s->buf, n);
        memmove(s->buf, s->buf + n, s->len - n);
        s->len -= n;
    }
    if (s->len == 0)
        s->notified = false;
    pthread_cond_broadcast(&s->drained);
    pthread_mutex_unlock(&s->mu);
    return n;
}

void a3012_session_write(int id, const uint8_t *bytes, size_t length) {
    struct session *s = session_get(id);
    if (s == NULL || s->tty == NULL)
        return;
    t_in_input = true;
    size_t done = 0;
    while (done < length) {
        ssize_t n = tty_input(s->tty, (const char *) bytes + done, length - done, 0);
        if (n <= 0)
            break;
        done += (size_t) n;
    }
    t_in_input = false;
}

void a3012_session_resize(int id, int cols, int rows) {
    struct session *s = session_get(id);
    if (s == NULL || s->tty == NULL)
        return;
    lock(&s->tty->lock);
    tty_set_winsize(s->tty, (struct winsize_) {.col = cols, .row = rows});
    unlock(&s->tty->lock);
}

void a3012_session_signal(int id, int sig) {
    struct session *s = session_get(id);
    if (s == NULL || s->pid == 0 || s->exited)
        return;
    send_group_signal(s->pid, sig, SIGINFO_NIL);
}

void a3012_session_hangup(int id) {
    struct session *s = session_get(id);
    if (s == NULL || s->tty == NULL)
        return;
    lock(&s->tty->lock);
    tty_hangup(s->tty);
    unlock(&s->tty->lock);
}

void a3012_session_release(int id) {
    struct session *s = session_get(id);
    if (s == NULL)
        return;
    pthread_mutex_lock(&g_table_mu);
    g_sessions[id] = NULL;
    pthread_mutex_unlock(&g_table_mu);
    pthread_mutex_lock(&s->mu);
    free(s->buf);
    s->buf = NULL;
    s->len = s->cap = 0;
    s->ready = NULL;
    s->done = NULL;
    pthread_mutex_unlock(&s->mu);
    if (s->tty != NULL) {
        struct tty *tty = s->tty;
        s->tty = NULL;
        tty_release(tty);  // drop our reference so the pty number can be reused
    }
    // `s` itself is intentionally leaked (a few bytes): the guest tty may still reference it.
}
