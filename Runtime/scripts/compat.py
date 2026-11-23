#!/usr/bin/env python3
"""Runs real tools inside the Alpine rootfs on the host-built iSH emulator and prints a markdown table.
usage: compat.py <ish-binary> <fakefs-dir> <branch>   (informational; never fails the build)"""
import subprocess
import sys
import time

ish, root, branch = sys.argv[1:4]

STEPS = [
    ("apk update", "apk update", 300),
    ("python3", "apk add --no-cache python3 && python3 -c 'import sys; print(sys.version.split()[0])'", 900),
    ("pip", "apk add --no-cache py3-pip && pip --version | cut -d' ' -f2", 600),
    ("nodejs", "apk add --no-cache nodejs npm && node -p 'process.version + \" npm \" + require(\"child_process\").execSync(\"npm -v\")'", 900),
    ("git", "apk add --no-cache git && git --version", 600),
    ("sudo", "apk add --no-cache sudo && sudo -V | head -1", 300),
    ("gcc build", "apk add --no-cache build-base && printf '#include <stdio.h>\\nint main(){puts(\"cc-ok\");}' > /tmp/t.c && gcc /tmp/t.c -o /tmp/t && /tmp/t", 1500),
    ("apt shim", "apt install -y curl && curl --version | head -1", 600),
]

rows = []
for label, cmd, limit in STEPS:
    start = time.time()
    try:
        p = subprocess.run([ish, "-f", root, "/bin/sh", "-c", cmd], capture_output=True, text=True, timeout=limit, stdin=subprocess.DEVNULL)
        ok = p.returncode == 0
        tail = (p.stdout.strip().splitlines() or [""])[-1] if ok else ((p.stdout + p.stderr).strip().splitlines() or ["(no output)"])[-1]
    except subprocess.TimeoutExpired:
        ok, tail = False, "timeout after %ds" % limit
    rows.append((label, ok, tail[:90], time.time() - start))
    print("%-10s %-5s %6.0fs  %s" % (label, "OK" if ok else "FAIL", rows[-1][3], tail[:90]), flush=True)

print("\n### Alpine %s on the iSH emulator\n" % branch)
print("| step | result | time | detail |\n|---|---|---|---|")
for label, ok, tail, secs in rows:
    print("| %s | %s | %.0fs | `%s` |" % (label, "✅" if ok else "❌", secs, tail.replace("|", "/")))
