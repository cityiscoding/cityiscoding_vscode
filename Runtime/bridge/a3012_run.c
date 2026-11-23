// Runs one shell command through the bridge (same pty path the app uses) and prints its output.
// usage: a3012_run <fakefs-dir> <workspace-dir> <tmp-dir> <timeout-sec> <command>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "a3012_bridge.h"

static volatile int g_done, g_status;
static void on_ready(void *ctx) { (void) ctx; }
static void on_done(void *ctx, int status) { (void) ctx; g_status = status; g_done = 1; }
static void on_fatal(const char *m) { fprintf(stderr, "FATAL: %s\n", m); }

int main(int argc, char **argv) {
    if (argc != 6) {
        fprintf(stderr, "usage: %s <fakefs-dir> <workspace-dir> <tmp-dir> <timeout-sec> <command>\n", argv[0]);
        return 2;
    }
    if (a3012_boot(argv[1], argv[3], on_fatal) < 0 || a3012_mount_host_dir(argv[2], "/workspace") < 0) {
        fprintf(stderr, "boot/mount failed\n");
        return 2;
    }
    const char *args[] = {"/bin/sh", "-c", argv[5], NULL};
    const char *env[] = {"TERM=dumb", "HOME=/root", "NO_COLOR=1", "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", NULL};
    int id = a3012_session_start("/bin/sh", args, env, "/workspace", 200, 50, on_ready, on_done, NULL);
    if (id < 0) { fprintf(stderr, "start failed %d\n", id); return 2; }
    time_t start = time(NULL);
    int timeout = atoi(argv[4]), killed = 0;
    uint8_t buf[4096];
    for (;;) {
        size_t n;
        while ((n = a3012_session_read(id, buf, sizeof(buf))) > 0) fwrite(buf, 1, n, stdout);
        fflush(stdout);
        if (g_done) { usleep(100000); while ((n = a3012_session_read(id, buf, sizeof(buf))) > 0) fwrite(buf, 1, n, stdout); break; }
        if (!killed && time(NULL) - start > timeout) { a3012_session_signal(id, 9); killed = 1; fprintf(stderr, "[timeout]\n"); }
        usleep(10000);
    }
    fflush(stdout);
    int code = (g_status & 0x7f) ? 128 + (g_status & 0x7f) : (g_status >> 8);
    return code;
}
