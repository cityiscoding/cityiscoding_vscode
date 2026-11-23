// Host-side (macOS CI) self-test of the bridge: boots the Alpine rootfs and exercises sessions.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "a3012_bridge.h"

struct run {
    int id;
    volatile int done;
    volatile int status;
    char out[1 << 16];
    size_t len;
};

static void on_ready(void *ctx) { (void) ctx; }
static void on_done(void *ctx, int status) {
    struct run *r = ctx;
    r->status = status;
    r->done = 1;
}
static void on_fatal(const char *m) { fprintf(stderr, "FATAL: %s\n", m); }

static void pump(struct run *r) {
    uint8_t buf[4096];
    size_t n;
    while ((n = a3012_session_read(r->id, buf, sizeof(buf))) > 0) {
        if (r->len + n < sizeof(r->out) - 1) {
            memcpy(r->out + r->len, buf, n);
            r->len += n;
            r->out[r->len] = 0;
        }
    }
}

static int wait_for(struct run *r, const char *needle, int seconds) {
    for (int i = 0; i < seconds * 100; i++) {
        pump(r);
        if (needle != NULL && strstr(r->out, needle) != NULL)
            return 1;
        if (needle == NULL && r->done) {
            usleep(50000);
            pump(r);
            return 1;
        }
        usleep(10000);
    }
    pump(r);
    return 0;
}

static int start(struct run *r, const char *const *argv, const char *cwd) {
    const char *env[] = {"TERM=xterm-256color", "HOME=/root", "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", NULL};
    r->id = a3012_session_start(argv[0], argv, env, cwd, 80, 24, on_ready, on_done, r);
    return r->id;
}

static int failures;
#define CHECK(cond, msg, r) do { if (!(cond)) { failures++; fprintf(stderr, "FAIL: %s\n--- output ---\n%s\n--------------\n", msg, (r)->out); } else { printf("ok: %s\n", msg); } } while (0)

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);  // keep a trail in CI logs if the emulator crashes
    setvbuf(stderr, NULL, _IONBF, 0);
    if (argc != 4) {
        fprintf(stderr, "usage: %s <fakefs-dir> <workspace-dir> <tmp-dir>\n", argv[0]);
        return 2;
    }
    printf("stage: boot\n");
    int err = a3012_boot(argv[1], argv[3], on_fatal);
    if (err < 0) { fprintf(stderr, "boot failed: %d\n", err); return 1; }
    printf("stage: mount\n");
    err = a3012_mount_host_dir(argv[2], "/workspace");
    if (err < 0) { fprintf(stderr, "mount failed: %d\n", err); return 1; }

    static struct run a, b, c, d;

    const char *cmd1[] = {"/bin/sh", "-c", "echo hello-3012; uname -m; cat /workspace/host.txt; echo from-guest > /workspace/guest.txt; exit 7", NULL};
    start(&a, cmd1, "/workspace");
    CHECK(a.id > 0, "exec session starts", &a);
    wait_for(&a, NULL, 60);
    CHECK(a.done && (a.status >> 8) == 7, "exit status 7 propagated", &a);
    CHECK(strstr(a.out, "hello-3012") != NULL, "stdout captured", &a);
    CHECK(strstr(a.out, "i686") != NULL || strstr(a.out, "i586") != NULL, "guest is x86", &a);
    CHECK(strstr(a.out, "host-file-content") != NULL, "host file visible in /workspace", &a);
    char p[1024];
    snprintf(p, sizeof(p), "%s/guest.txt", argv[2]);
    CHECK(access(p, F_OK) == 0, "guest write visible on host", &a);
    a3012_session_release(a.id);

    const char *cmd2[] = {"/bin/sh", NULL};
    start(&b, cmd2, "/");
    CHECK(b.id > 0, "interactive shell starts", &b);
    const char *line = "echo $((6*7))\n";
    a3012_session_write(b.id, (const uint8_t *) line, strlen(line));
    CHECK(wait_for(&b, "\r\n42", 60), "interactive echo/arithmetic", &b);
    a3012_session_resize(b.id, 100, 30);
    line = "stty size\n";
    a3012_session_write(b.id, (const uint8_t *) line, strlen(line));
    CHECK(wait_for(&b, "30 100", 30), "resize reaches guest", &b);
    line = "exit\n";
    a3012_session_write(b.id, (const uint8_t *) line, strlen(line));
    wait_for(&b, NULL, 30);
    CHECK(b.done, "shell exits on 'exit'", &b);
    a3012_session_release(b.id);

    const char *cmd3[] = {"/bin/sleep", "1000", NULL};
    start(&c, cmd3, "/");
    sleep(2);
    a3012_session_signal(c.id, 9);
    wait_for(&c, NULL, 20);
    CHECK(c.done, "SIGKILL terminates the process group", &c);
    a3012_session_release(c.id);

    const char *cmd4[] = {"/bin/sh", "-c", "i=0; while [ $i -lt 2000 ]; do echo line-$i; i=$((i+1)); done", NULL};
    start(&d, cmd4, "/");
    wait_for(&d, NULL, 60);
    CHECK(strstr(d.out, "line-1999") != NULL, "bulk output delivered", &d);
    a3012_session_release(d.id);

    printf(failures ? "SELFTEST FAILED (%d)\n" : "SELFTEST PASSED\n", failures);
    _exit(failures ? 1 : 0);  // skip exit() teardown while emulator threads are alive
}
