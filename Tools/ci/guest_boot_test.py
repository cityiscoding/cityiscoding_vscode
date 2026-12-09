#!/usr/bin/env python3
"""Boots a terminal Linux the way the app sets it up, in QEMU on a CI runner.

Usage: guest_boot_test.py netboot|dietpi --work DIR      (run from the repository root)

The guest scripts are read from the Swift sources, so what is tested is what the app sends. Needs
qemu-system-aarch64, qemu-img, the AAVMF firmware and (for DietPi) sshpass.
"""
import argparse
import functools
import hashlib
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.request
import uuid

SCRIPTS = "Sources/Services/GuestScripts.swift"
TOOL_SCRIPTS = "Sources/Services/GuestToolScripts.swift"
SETUP = "Sources/Services/VMGuestSetup.swift"
NETBOOT = "https://deb.debian.org/debian/dists/trixie/main/installer-arm64/current/images/"
DIETPI = "https://dietpi.com/downloads/images/DietPi_VM-UEFI-ARMv8-Trixie.qcow2"
ANSI = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|\x1b[()][0-9A-Za-z]|\x1b[=>]")
START = time.time()
# The 9p shares the app gives every terminal VM (VirtualMachineService.sharedFolders), same tags.
SHARE_TAGS = ["documents", "ext3012", "home3012", "syshome3012", "www3012", "srv3012"]


def gen(*arguments):
    """A guest script exactly as the app builds it, printed by Tools/ci/scriptgen (compiled from the Swift sources)."""
    binary = os.environ.get("SCRIPTGEN", "./scriptgen")
    result = subprocess.run([binary, *arguments], capture_output=True, text=True)
    if result.returncode != 0:
        raise Failed(f"scriptgen {' '.join(arguments[:1])} failed: {result.stderr.strip()}")
    return result.stdout


def distro_info(distro_id):
    """The app's catalog entry (download location and checksum list) for `distro_id`."""
    return dict(line.split("=", 1) for line in gen("distro", distro_id).splitlines() if "=" in line)


def log(message):
    print(f"[{time.time() - START:6.0f}s] {message}", flush=True)


def annotate(level, message):
    """A line the run page (and the public API) shows without the full log."""
    text = message.replace("%", "%25").replace("\r", "").replace("\n", "%0A")
    print(f"::{level}::{text[-3000:]}", flush=True)


class Failed(Exception):
    pass


def download(url, target=None, attempts=3):
    """GET `url` (into the file `target` when given). Every request names its client: dietpi.com answers 403 to
    Python's default name. Retried, because a mirror that drops one request should not fail an hour-long test."""
    request = urllib.request.Request(url, headers={"User-Agent": "guest-boot-test"})
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=600) as response:
                if target is None:
                    return response.read()
                with open(target, "wb") as file:
                    shutil.copyfileobj(response, file)
                return None
        except OSError as error:
            log(f"download {url} failed ({error}), attempt {attempt} of {attempts}")
            if attempt == attempts:
                raise Failed(f"cannot download {url}: {error}")
            time.sleep(20 * attempt)


# MARK: - Scripts from the Swift sources

def swift_string(source, after, raw=False):
    """The multi-line string literal that follows `after`, with Swift's indentation removed."""
    quote = '#"""' if raw else '"""'
    begin = source.index(quote, source.index(after)) + len(quote) + 1
    end = source.index('"""#' if raw else '"""', begin)
    body = source[begin:end]
    # The closing delimiter's indentation is what Swift removes from every line.
    lines = body.split("\n")
    indent = len(lines[-1])
    text = "\n".join(line[indent:] for line in lines[:-1])
    return text if raw else text.replace("\\\\", "\\")


def expand_snippets(source, text):
    """Swift's `\\#(name)` interpolations of other raw-string snippets, as the app builds the script."""
    def one(match):
        return swift_string(source, "static let " + match.group(1) + " = ", raw=True)
    return re.sub(r"\\#\((\w+)\)", one, text)


def netboot_files(server, key):
    source = open(SCRIPTS, encoding="utf-8").read()
    marker = re.search(r'netinstDoneMarker = "([^"]+)"', source).group(1)
    preseed = swift_string(source, "func netinstPreseed(")
    preseed = (preseed.replace("\\(rootPassword)", str(uuid.uuid4())).replace("\\(server)", server)
               .replace("\\(netinstDoneMarker)", marker))
    late = "#!/bin/sh\nKEY='" + key + "'\n" + swift_string(source, "func netinstLateScript(", raw=True) + "\n"
    block = source[source.index("func netinstGrubCommands("):]
    block = block[:block.index("\n    }")]
    commands = [c.replace("\\(server)", server) for c in re.findall(r'"((?:[^"\\]|\\.)*)"', block)]
    if "\\(" in preseed or len(commands) != 3:
        raise Failed("could not read the netboot scripts from the Swift source")
    return marker, preseed, late, commands


def dietpi_launch(key):
    source = open(SCRIPTS, encoding="utf-8").read()
    tools = open(TOOL_SCRIPTS, encoding="utf-8").read()
    heal = swift_string(tools, "static let aptHeal", raw=True)
    script = ("KEY='" + key + "'\n" + swift_string(source, "let dietpiFirstBootHead", raw=True) + "\n"
              + "cat > /usr/local/sbin/cityiscoding-apt-heal <<'A3012_APT_HEAL'\n" + heal
              + "\nA3012_APT_HEAL\nchmod 755 /usr/local/sbin/cityiscoding-apt-heal\n"
              + swift_string(source, "let dietpiFirstBootTail", raw=True))
    script = expand_snippets(source, script)
    if "\\#(" in script:
        raise Failed("an interpolation in the DietPi script was not expanded")
    import base64
    setup = open(SETUP, encoding="utf-8").read()
    length = int(re.search(r"let pieceLength = (\d+)", setup).group(1))
    encoded = base64.b64encode(script.encode()).decode()
    # The same commands VMGuestSetup builds: the script in pieces, then the launcher.
    commands = [f"printf %s '{encoded[i:i + length]}' {'>' if i == 0 else '>>'} /root/cityiscoding-setup.b64"
                for i in range(0, len(encoded), length)]
    commands.append(swift_string(setup, "let launch = "))
    for command in commands:
        # Dropbear's limit, counting the wrapper the app adds around each command.
        if len(command.encode()) + 40 > 9000:
            raise Failed(f"a DietPi command is {len(command.encode())} bytes: Dropbear takes at most 9000")
    return commands


# MARK: - VM

class VM:
    def __init__(self, work, disk, disk_format, port, iso=None, seed=None):
        code = "/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd"
        if not os.path.exists(code):
            code = "/usr/share/AAVMF/AAVMF_CODE.fd"
        shutil.copy("/usr/share/AAVMF/AAVMF_VARS.fd", f"{work}/efi-vars.fd")
        args = ["qemu-system-aarch64", "-machine", "virt,gic-version=3", "-cpu", "cortex-a76",
                "-accel", "tcg,thread=multi,tb-size=512", "-smp", "4", "-m", "768", "-rtc", "base=utc",
                "-device", "virtio-rng-pci",
                "-drive", f"if=pflash,format=raw,unit=0,file={code},readonly=on",
                "-drive", f"if=pflash,format=raw,unit=1,file={work}/efi-vars.fd",
                "-drive", f"if=none,id=hd0,file={disk},format={disk_format},cache=unsafe,discard=unmap",
                "-device", "virtio-blk-pci,drive=hd0,bootindex=1"]
        if iso:
            args += ["-device", "virtio-scsi-pci,id=scsi0",
                     "-drive", f"if=none,id=cd0,file={iso},format=raw,media=cdrom,readonly=on",
                     "-device", "scsi-cd,bus=scsi0.0,drive=cd0,bootindex=0,id=installcd"]
        if seed:
            # The app's cloud-init seed: a read-only FAT view of a directory, labelled cidata.
            args += ["-drive", f"if=none,id=seed,driver=vvfat,dir={seed},label=cidata,read-only=on",
                     "-device", "virtio-blk-pci,drive=seed"]
        # The app's shares (iPhone folders): the hooks mount them, and the test reads what the guest wrote.
        for index, tag in enumerate(SHARE_TAGS):
            folder = f"{work}/shares/{tag}"
            os.makedirs(folder, exist_ok=True)
            args += ["-fsdev", f"local,id=fs{index},path={folder},security_model=none",
                     "-device", f"virtio-9p-pci,fsdev=fs{index},mount_tag={tag}"]
        args += ["-netdev", f"user,id=net0,hostfwd=tcp:127.0.0.1:{port}-:22",
                 "-device", "virtio-net-pci,netdev=net0,romfile=",
                 "-display", "none", "-monitor", "none",
                 "-chardev", f"socket,id=con0,path={work}/s,server=on,wait=off", "-serial", "chardev:con0",
                 "-qmp", f"unix:{work}/q,server=on,wait=off"]
        self.text = ""
        self.log = open(f"{work}/console.log", "wb")
        self.process = subprocess.Popen(args)
        self.console = self._connect(f"{work}/s")
        self.qmp = self._connect(f"{work}/q")
        threading.Thread(target=self._drain, daemon=True).start()
        self.command("qmp_capabilities")

    def _connect(self, path):
        for _ in range(300):
            if self.process.poll() is not None:
                raise Failed("QEMU exited at start")
            connection = socket.socket(socket.AF_UNIX)
            try:
                connection.connect(path)
                return connection
            except OSError:
                time.sleep(0.2)
        raise Failed("no QEMU socket")

    def _drain(self):
        while True:
            try:
                data = self.console.recv(65536)
            except OSError:
                return
            if not data:
                return
            self.log.write(data)
            self.log.flush()
            self.text += data.decode(errors="replace")

    def command(self, name, **arguments):
        message = {"execute": name}
        if arguments:
            message["arguments"] = arguments
        self.qmp.sendall((json.dumps(message) + "\n").encode())
        time.sleep(0.5)
        return self.qmp.recv(65536).decode()

    def clean(self, since):
        return ANSI.sub("", self.text[since:]).replace("\r", "")

    def wait(self, needles, timeout, since):
        deadline = time.time() + timeout
        while time.time() < deadline:
            text = self.clean(since)
            for needle in needles:
                if needle in text:
                    return needle
            if self.process.poll() is not None:
                raise Failed("QEMU stopped:\n" + self.tail())
            time.sleep(0.5)
        return None

    def tail(self, size=1500):
        lines = [line.strip() for line in self.clean(max(0, len(self.text) - 8000)).split("\n") if line.strip()]
        return "\n".join(lines)[-size:]

    def send(self, text):
        self.console.sendall(text.encode())

    def stop(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()


def ssh(work, port, command, password=None, timeout=300, stdin=None):
    # ConnectTimeout covers the key exchange too, which is slow on an emulated CPU.
    options = ["-p", str(port), "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
               "-o", "ConnectTimeout=90", "-o", "LogLevel=ERROR"]
    if password:
        # The key exchange the app uses (NIOSSH), not OpenSSH's much heavier post-quantum default.
        argv = ["sshpass", "-p", password, "ssh"] + options + ["-o", "PubkeyAuthentication=no",
                                                               "-o", "KexAlgorithms=curve25519-sha256"]
    else:
        argv = ["ssh", "-i", f"{work}/key", "-o", "BatchMode=yes"] + options
    try:
        result = subprocess.run(argv + ["root@127.0.0.1", command], capture_output=True, text=True, timeout=timeout,
                                input=stdin)
    except subprocess.TimeoutExpired:
        return 124, ""
    return result.returncode, (result.stdout + result.stderr).strip()


# Where sshd has PerSourcePenalties (OpenSSH 9.8+), QEMU's network must be exempt (the app's connections come from it).
PENALTY_CHECK = ("if sshd -T 2>/dev/null | grep -qi '^persourcepenalties'; then "
                 "sshd -T | grep -i '^persourcepenaltyexemptlist' | grep -q '10.0.2.0/24'; echo penalties-exempt; fi; ")
CHECKS = ("set -e; . /etc/os-release; echo \"$PRETTY_NAME\"; command -v git curl sudo tmux socat rsync >/dev/null; "
          "passwd -S root | grep -q '^root L'; sshd -T | grep -qi '^maxsessions 64'; sshd -T | grep -qi '^passwordauthentication no'; "
          "grep -q '^documents /documents 9p' /etc/fstab; modprobe 9pnet_virtio; mountpoint -q /documents; mountpoint -q /root; "
          "command -v apk >/dev/null; command -v apt-get >/dev/null; apt-get --version >/dev/null; sudo -n true; " + PENALTY_CHECK + "df -h / | tail -1; echo checks-ok")
# OpenWrt / Void written from the Alpine ISO (GuestScripts.helperInstall): the hooks mount the shares at every boot (no
# fstab lines), so /proc/mounts is checked; their own package managers instead of apt.
_SHARES_MOUNTED = ("awk '$2==\"/documents\" && $3==\"9p\" {f=1} END {exit !f}' /proc/mounts; "
                   "awk '$2==\"/root\" && $3==\"9p\" {f=1} END {exit !f}' /proc/mounts; ")
CHECKS_OPENWRT = ("set -e; . /etc/os-release; echo \"$PRETTY_NAME\"; echo check:sshd; sshd -T | grep -qi '^maxsessions 64'; " +
                  "echo check:shares; " + _SHARES_MOUNTED + "echo check:commands; " +
                  "command -v git tmux bash nohup base64 sudo >/dev/null; echo check:apk; apk --version >/dev/null; echo check:sudo; sudo -n true; " +
                  "df -h / | tail -1; echo checks-ok")
CHECKS_VOID = ("set -e; . /etc/os-release; echo \"$PRETTY_NAME\"; echo check:sshd; sshd -T | grep -qi '^maxsessions 64'; " +
               "echo check:shares; " + _SHARES_MOUNTED + "echo check:commands; " +
               "command -v git tmux bash sudo >/dev/null; echo check:xbps; xbps-query --version >/dev/null; echo check:sudo; sudo -n true; ldd --version | head -n 1; " +
               "df -h / | tail -1; echo checks-ok")
# Alpine as installed by the app: busybox passwd has no -S, and the toolchains come later (AlpineProvisioner).
CHECKS_ALPINE = ("set -e; . /etc/os-release; echo \"$PRETTY_NAME\"; sshd -T | grep -qi '^maxsessions 64'; "
                 "grep -q '^documents /documents 9p' /etc/fstab; modprobe 9pnet_virtio; mountpoint -q /documents; "
                 "mountpoint -q /root; command -v apt >/dev/null; apk --version >/dev/null; sudo -n true; " + PENALTY_CHECK + "df -h / | tail -1; echo checks-ok")


def why_no_login(port):
    """What the SSH port answers, and where OpenSSH gets to: shown when the default login never works."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=60) as connection:
            connection.settimeout(60)
            banner = connection.recv(256).decode(errors="replace").strip() or "(closed without a banner)"
    except OSError as error:
        banner = f"({type(error).__name__}: {error})"
    try:
        result = subprocess.run(["sshpass", "-p", "dietpi", "ssh", "-vv", "-p", str(port), "-o", "StrictHostKeyChecking=no",
                                 "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=90", "-o", "PubkeyAuthentication=no",
                                 "-o", "KexAlgorithms=curve25519-sha256", "root@127.0.0.1", "true"],
                                capture_output=True, text=True, timeout=150)
        trace = f"exit {result.returncode}\n" + "\n".join(result.stderr.splitlines()[-12:])
    except subprocess.TimeoutExpired:
        trace = "ssh did not return within 150 s"
    return f"port banner: {banner}\n{trace}"


def wait_for_key_login(vm, work, port, minutes):
    deadline = time.time() + minutes * 60
    while time.time() < deadline:
        code, _ = ssh(work, port, "true", timeout=60)
        if code == 0:
            return
        if vm.process.poll() is not None:
            raise Failed("QEMU stopped while waiting for SSH")
        time.sleep(10)
    raise Failed("no key login:\n" + vm.tail())


def run_hooks(work, port, label):
    """The hooks the app runs after every boot (GuestScripts.hooks), the real text, as root over SSH."""
    script = gen("hooks", "CI")
    # Like the app: the script is a file and runs with stdin closed (a command reading stdin must get end-of-file).
    code, output = ssh(work, port, "mkdir -p /var/lib/3012/hooks && cat > /var/lib/3012/hooks/hooks.sh && echo uploaded",
                       timeout=300, stdin=script)
    if code != 0 or "uploaded" not in output:
        raise Failed(f"cannot upload the hooks ({label}):\n{output[-500:]}")
    began = time.time()
    code, output = ssh(work, port, "sh /var/lib/3012/hooks/hooks.sh </dev/null 2>&1", timeout=40 * 60)
    took = int(time.time() - began)
    tail = "\n".join(output.splitlines()[-15:])
    if code != 0 or "hooks-ok" not in output:
        raise Failed(f"hooks ({label}) exit {code} after {took} s:\n{tail}")
    annotate("notice", f"hooks ({label}) ok in {took} s")
    return took


def check_shares(work, port):
    """The guest writes into /documents and /root; the files must appear in the host folders behind the shares."""
    token = uuid.uuid4().hex
    code, output = ssh(work, port, f"echo {token} > /documents/ci-token && echo {token} > /root/ci-token && "
                                   "sync && echo shares-written", timeout=120)
    if code != 0 or "shares-written" not in output:
        raise Failed("cannot write into the shares:\n" + output)
    for tag in ("documents", "home3012"):
        path = f"{work}/shares/{tag}/ci-token"
        if not os.path.exists(path) or open(path).read().strip() != token:
            raise Failed(f"the guest's file did not reach the host through the {tag} share")
    annotate("notice", "9p shares: guest → host round trip ok (documents, /root)")


SSH_BASE = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=90",
            "-o", "LogLevel=ERROR", "-o", "BatchMode=yes"]


def open_master(work, port):
    """One connection kept open for diagnostics: it still works when sshd refuses new ones."""
    subprocess.run(["ssh", "-i", f"{work}/key", "-p", str(port)] + SSH_BASE +
                   ["-o", "ControlMaster=yes", "-o", f"ControlPath={work}/cm", "-o", "ControlPersist=3600", "-fN",
                    "root@127.0.0.1"], capture_output=True, text=True, timeout=180)


def via_master(work, port, command, timeout=120):
    try:
        result = subprocess.run(["ssh", "-p", str(port)] + SSH_BASE + ["-o", f"ControlPath={work}/cm", "root@127.0.0.1", command],
                                capture_output=True, text=True, timeout=timeout)
        return (result.stdout + result.stderr).strip()
    except subprocess.TimeoutExpired:
        return "(diagnostics timed out)"


def why_no_key_login(work, port):
    client = subprocess.run(["ssh", "-vvv", "-i", f"{work}/key", "-p", str(port)] + SSH_BASE + ["root@127.0.0.1", "true"],
                            capture_output=True, text=True, timeout=150)
    trace = "\n".join(line for line in client.stderr.splitlines() if not line.startswith("debug3"))[-2500:]
    server = via_master(work, port, "S=$(command -v sshd || echo /usr/sbin/sshd); $S -V 2>&1; "
                        "$S -T 2>&1 | grep -iE 'penalt|authorizedkeys|strictmodes|maxstartups|maxsessions'; "
                        "ls -lan /etc/ssh/authorized_keys /root /root/.ssh 2>&1 | head -20; "
                        "(journalctl -u ssh -u sshd --no-pager -n 40 2>/dev/null || tail -n 40 /var/log/messages 2>/dev/null)")
    return f"client exit {client.returncode}:\n{trace}\n--- guest (over the open connection):\n{server[-3500:]}"


def check_toolchain(work, port):
    """The app's toolchain install job (ToolchainJob), the real text: started detached by one SSH session that ends at
    once, then followed with fresh connections only, the way the app keeps following it after a dropped connection.
    A name the system does not have must be reported and skipped, not fail the install."""
    code, os_id = ssh(work, port, ". /etc/os-release; echo \"$ID\"", timeout=120)
    system = {"alpine": "alpine", "ubuntu": "ubuntu", "openwrt": "openwrt", "void": "void"}.get(
        os_id.strip().splitlines()[-1] if os_id.strip() else "", "debian")
    ghost = "cityiscoding-no-such-package"
    code, output = ssh(work, port, gen("toolchain-launch", system, "jq", "tree", ghost), timeout=180)
    if "tc-started" not in output:
        raise Failed(f"toolchain job did not start ({system}, exit {code}):\n{output[-800:]}")
    began = time.time()
    offset, log_text, done, result = 0, "", None, ""
    while time.time() - began < 30 * 60:
        time.sleep(3)
        code, output = ssh(work, port, gen("toolchain-poll", str(offset)), timeout=120)
        if code != 0 or "__RESULT\n" not in output or "__NEXT:" not in output:
            continue  # a dropped poll is only retried, like the app does
        offset = int(re.search(r"__NEXT:(\d+)", output).group(1))
        result, _, chunk = output.partition("__RESULT\n")[2].partition("__LOG\n")
        chunk = chunk.rsplit("__TC_END__", 1)[0][:-1]
        log_text += chunk
        finished = re.search(r"^__DONE:(\d+)$", output, re.M)
        if finished:
            done = int(finished.group(1))
            break
        if "__ALIVE" not in output:
            raise Failed(f"toolchain job died without an exit code ({system}):\n{log_text[-1500:]}")
    if done is None:
        raise Failed(f"toolchain job still running after 30 minutes ({system}):\n{log_text[-1500:]}")
    fields = dict(line.split("=", 1) for line in result.splitlines() if "=" in line)
    if done != 0 or fields.get("status") != "ok" or ghost not in fields.get("unavailable", "").split():
        raise Failed(f"toolchain job result ({system}, exit {done}): {fields}\n{log_text[-1500:]}")
    code, output = ssh(work, port, "command -v jq && command -v tree && echo toolchain-tools-ok", timeout=120)
    if "toolchain-tools-ok" not in output:
        raise Failed(f"toolchain job reported ok but the tools are missing ({system}):\n{output}")
    annotate("notice", f"toolchain job ({system}) ok in {int(time.time() - began)} s, skipped {ghost}")


def check_graphify(work, port):
    """graphify as the app runs it: installed on its own once the VM is ready (GraphContext.installScript, started by
    AlpineProvisioner; a second run must do nothing), then the graph is built and, after an edit, updated
    (GraphContext.vmScript, the real text). Reported, never fails the boot test: it downloads from GitHub and PyPI
    (musl guests: the wheels graphify-wheels.yml publishes)."""
    project = "/root/graphify-ci"
    code, output = ssh(work, port, f"rm -rf {project} && mkdir -p {project}/Sources && cd {project} && "
                       "printf 'struct Engine {\\n  func start() { Helper().run() }\\n}\\n' > Sources/Engine.swift && "
                       "printf 'struct Helper {\\n  func run() {}\\n}\\n' > Sources/Helper.swift && "
                       "printf 'def main():\\n    return 1\\n' > tool.py && echo setup-ok", timeout=120)
    if "setup-ok" not in output:
        annotate("warning", f"graphify: could not create the sample project:\n{output[-600:]}")
        return
    began = time.time()
    code, output = ssh(work, port, gen("graphify-install"), timeout=25 * 60)
    install = int(time.time() - began)
    if code == 124:
        annotate("warning", "graphify: install still running after 25 minutes")
        return
    if code != 0:
        annotate("warning", f"graphify: install failed (exit {code}) after {install} s:\n{output[-1500:]}")
        return
    how = " from the prebuilt musl wheels" if "prebuilt musl wheels" in output else ""
    # The app runs it at every boot: once installed it must be quick and silent.
    began = time.time()
    code, again = ssh(work, port, gen("graphify-install"), timeout=5 * 60)
    recheck = int(time.time() - began)
    if code != 0 or again.strip():
        annotate("warning", f"graphify: the install script did not stay quiet once installed (exit {code}):\n{again[-600:]}")
        return
    began = time.time()
    code, output = ssh(work, port, gen("graphify", project), timeout=15 * 60)
    first = int(time.time() - began)
    if code == 124:
        annotate("warning", "graphify: first build still running after 15 minutes")
        return
    # graph.json is compact JSON: "label":"Engine".
    _, found = ssh(work, port, f"grep -q -E '\"label\": ?\"Engine\"' {project}/graphify-out/graph.json && echo label-found", timeout=60)
    if code != 0 or "label-found" not in found:
        annotate("warning", f"graphify: first build failed (exit {code}) after {first} s:\n{output[-1500:]}")
        return
    ssh(work, port, f"printf 'struct Extra {{ func go() {{}} }}\\n' > {project}/Sources/Extra.swift", timeout=60)
    began = time.time()
    code, output = ssh(work, port, gen("graphify", project), timeout=10 * 60)
    second = int(time.time() - began)
    _, found = ssh(work, port, f"grep -q -E '\"label\": ?\"Extra\"' {project}/graphify-out/graph.json && echo label-found; "
                   "ls -d ~/.local/share/uv/python/* 2>/dev/null | head -n 1", timeout=60)
    if code != 0 or "label-found" not in found:
        annotate("warning", f"graphify: update after an edit failed (exit {code}) after {second} s:\n{output[-1500:]}")
        return
    annotate("notice", f"graphify: installed{how} in {install} s (checked again in {recheck} s), built in {first} s, "
                       f"updated after an edit in {second} s\n{found.strip()}")


def verify(work, port, checks=CHECKS):
    open_master(work, port)
    first = run_hooks(work, port, "first boot")
    # /root is now the shared folder: the app's key must still log in (it is kept in /etc/ssh/authorized_keys), and a
    # new connection must be accepted at once (OpenSSH 9.8+ penalties locked the app out).
    # Like the app's connect loop: a login right as sshd re-executes may be dropped, so a few tries a few seconds apart.
    for attempt in range(1, 5):
        code, _ = ssh(work, port, "true", timeout=120)
        if code == 0:
            break
        log(f"key login after the hooks: attempt {attempt} failed (exit {code})")
        time.sleep(3)
    if code != 0:
        raise Failed("key login fails after the hooks mounted the shared /root\n" + why_no_key_login(work, port))
    # The app opens several connections in a row (terminals, agents, status checks): none may be refused.
    for attempt in range(1, 6):
        code, _ = ssh(work, port, "true", timeout=120)
        if code != 0:
            raise Failed(f"fresh connection {attempt} of 5 refused after the hooks\n" + why_no_key_login(work, port))
    # Exercise a real small package installation on native apt guests in disposable CI VMs.
    code, output = ssh(work, port, "if ! command -v dpkg >/dev/null 2>&1; then echo alpine-skip; else "
                       "apt-get -o DPkg::Lock::Timeout=900 update && "
                       "apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends sl && "
                       "dpkg-query -W -f='${Status}' sl | grep -q 'install ok installed' && "
                       "sudo -n true && echo apt-install-ok; fi", timeout=900)
    if code != 0 or not ("apt-install-ok" in output or "alpine-skip" in output):
        raise Failed("native apt install/sudo check failed:\n" + output[-2000:])
    check_toolchain(work, port)
    second = run_hooks(work, port, "second run, idempotent")
    code, output = ssh(work, port, checks)
    if code != 0 or "checks-ok" not in output:
        _, state = ssh(work, port, "sshd -T 2>&1 | grep -i -E 'maxsessions|error'; grep -n -i -E '^[[:space:]]*(maxsessions|match)' "
                       "/etc/ssh/sshd_config; grep ' 9p ' /proc/mounts; for c in git tmux bash nohup base64 sudo; do "
                       "command -v $c >/dev/null || echo \"missing $c\"; done; sudo -n true 2>&1 | tail -n 2", timeout=120)
        raise Failed("the installed system fails a check:\n" + output + "\n--- state:\n" + state)
    check_shares(work, port)
    annotate("notice", f"{output}\nhooks: {first} s first, {second} s again")
    check_graphify(work, port)


# MARK: - Netboot

def netboot(work, port, key):
    sums = download(NETBOOT + "SHA256SUMS").decode()
    digest = next(line.split()[0] for line in sums.splitlines() if line.endswith("./netboot/mini.iso"))
    iso = f"{work}/mini.iso"
    download(NETBOOT + "netboot/mini.iso", iso)
    if hashlib.sha256(open(iso, "rb").read()).hexdigest() != digest:
        raise Failed("mini.iso checksum mismatch")
    os.makedirs(f"{work}/www", exist_ok=True)

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, fmt, *args):
            log("served " + self.requestline)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=f"{work}/www"))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    marker, preseed, late, commands = netboot_files(f"http://10.0.2.2:{server.server_address[1]}", key)
    open(f"{work}/www/preseed.cfg", "w").write(preseed)
    open(f"{work}/www/late.sh", "w").write(late)
    with open(f"{work}/disk.img", "wb") as disk:
        disk.truncate(8 * 1024 ** 3)

    vm = VM(work, f"{work}/disk.img", "raw", port, iso=iso)
    try:
        if not vm.wait(["Graphical install"], 900, 0):
            raise Failed("no GRUB menu:\n" + vm.tail())
        mark = len(vm.text)
        vm.send("c")
        if not vm.wait(["grub>"], 120, mark):
            raise Failed("no GRUB prompt:\n" + vm.tail())
        for command in commands:
            for character in command:
                vm.send(character)
                time.sleep(0.04)
            vm.send("\n")
            time.sleep(3)
        log("installer started")
        stages = ["Configure the network", "Loading additional components", "Partition disks", "Installing the base system",
                  "Select and install software", "Install the GRUB boot loader", "Finishing the installation"]
        mark = len(vm.text)
        seen = set()
        asking_since = None
        deadline = time.time() + 150 * 60
        last = time.time()
        while marker not in vm.clean(mark):
            text = vm.clean(mark)
            for stage in stages:
                if stage not in seen and stage in text:
                    seen.add(stage)
                    log("stage: " + stage)
            recent = vm.clean(max(0, len(vm.text) - 3000))
            # A question stays on screen; a progress box is soon drawn over.
            if "<Go Back>" in recent:
                asking_since = asking_since or time.time()
                if time.time() - asking_since > 90:
                    raise Failed("the installer stopped to ask:\n" + vm.tail())
            else:
                asking_since = None
            if time.time() - last > 300:
                last = time.time()
                log("console: " + vm.tail(200).replace("\n", " | "))
            if vm.process.poll() is not None or time.time() > deadline:
                raise Failed("the installation did not finish:\n" + vm.tail())
            time.sleep(2)
        log("installed (marker seen)")
        mark = len(vm.text)
        hit = vm.wait(["Graphical install", "login:"], 1800, mark)
        log(f"after install: {hit}")
        if hit == "Graphical install":
            vm.command("eject", id="installcd", force=True)
            vm.command("system_reset")
        wait_for_key_login(vm, work, port, 20)
        verify(work, port)
    finally:
        vm.stop()


# MARK: - DietPi

def dietpi(work, port, key):
    disk = f"{work}/disk.qcow2"
    expected = download(DIETPI + ".sha256").decode().split()[0]
    download(DIETPI, disk)
    if hashlib.sha256(open(disk, "rb").read()).hexdigest() != expected:
        raise Failed("DietPi image checksum mismatch")
    launch = dietpi_launch(key)
    vm = VM(work, disk, "qcow2", port)
    try:
        deadline = time.time() + 45 * 60
        started = False
        refused = ""
        last = ""
        # The image reboots once and is reachable within minutes: do not spend an hour on a login that never comes.
        login_deadline = time.time() + 20 * 60
        while True:
            if not started and time.time() > login_deadline:
                raise Failed(f"the default login never worked.\nlast try: {refused}\n{why_no_login(port)}")
            if time.time() > deadline or vm.process.poll() is not None:
                stage = "script running" if started else "script never started"
                raise Failed(f"DietPi first boot did not finish ({stage}).\nlast: {last}\nlogin: {refused}\n{vm.tail(900)}")
            if not started:
                tried = time.time()
                for command in launch:
                    code, output = ssh(work, port, command, password="dietpi", timeout=150)
                    if code != 0:
                        break
                if "cityiscoding-started" in output:
                    # The app's SSH library allows a limited time for this step: keep an eye on it.
                    annotate("notice", f"password login and launch took {int(time.time() - tried)} s")
                    started = True
                    annotate("notice", f"first-boot script started after {int(time.time() - START) // 60} minutes")
                else:
                    refused = f"exit {code}: {output[-300:]}"
            else:
                code, output = ssh(work, port, "tail -c 4000 /root/cityiscoding-setup.log", password="dietpi", timeout=120)
                if code != 0:
                    if ssh(work, port, "true", timeout=60)[0] == 0:
                        break
                else:
                    if "3012-CLOUD-READY" in output:
                        break
                    if "cityiscoding-exit:" in output:
                        raise Failed("the first-boot script failed:\n" + output)
                    if output.splitlines() and output.splitlines()[-1] != last:
                        last = output.splitlines()[-1]
                        log(last[:200])
            time.sleep(10)
        log("script finished; waiting for OpenSSH")
        time.sleep(8)
        wait_for_key_login(vm, work, port, 10)
        if ssh(work, port, "true", password="dietpi", timeout=60)[0] == 0:
            raise Failed("the default password still works")
        verify(work, port)
    finally:
        vm.stop()


# MARK: - Alpine (the app's default-light system; the one that failed on a phone)

ALPINE = "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/"


def alpine_iso(work):
    yaml = download(ALPINE + "latest-releases.yaml").decode()
    entry = None
    for block in re.split(r"\n-", "\n" + yaml):
        if re.search(r"flavor:\s*alpine-virt\s*$", block, re.M):
            file = re.search(r"file:\s*(\S+\.iso)", block)
            sha = re.search(r"sha256:\s*([0-9a-f]{64})", block)
            if file and sha:
                entry = (file.group(1), sha.group(1))
                break
    if not entry:
        raise Failed("alpine-virt not found in latest-releases.yaml")
    iso = f"{work}/{entry[0]}"
    download(ALPINE + entry[0], iso)
    if hashlib.sha256(open(iso, "rb").read()).hexdigest() != entry[1]:
        raise Failed("Alpine ISO checksum mismatch")
    log(f"Alpine ISO {entry[0]}")
    return iso


def alpine(work, port, key, script=None, checks=CHECKS_ALPINE, label="Alpine"):
    """The app's Alpine-ISO install: setup-alpine, or (`script`) another system written from the live ISO."""
    iso = alpine_iso(work)
    with open(f"{work}/disk.img", "wb") as disk:
        disk.truncate(8 * 1024 ** 3)
    vm = VM(work, f"{work}/disk.img", "raw", port, iso=iso)
    try:
        # The same conversation as VMGuestSetup.run: root on the console, the script as base64, setup-alpine.
        if not vm.wait(["login:"], 25 * 60, 0):
            raise Failed("no login prompt on the ISO:\n" + vm.tail())
        mark = len(vm.text)
        vm.send("root\n")
        if not vm.wait(["# "], 120, mark):
            raise Failed("root login on the ISO failed:\n" + vm.tail())
        vm.send("stty -echo\n")
        time.sleep(0.5)
        script = script or gen("alpine-install", key)
        import base64
        encoded = base64.encodebytes(script.encode()).decode()  # 76-character lines, like the app
        mark = len(vm.text)
        vm.send("cat > /tmp/3012.b64 <<'3012EOF'\n")
        for line in encoded.splitlines():
            vm.send(line + "\n")
            time.sleep(0.008)
        vm.send("3012EOF\nbase64 -d /tmp/3012.b64 > /tmp/3012-install.sh && echo 3012-UP\"\"LOADED\n")
        if not vm.wait(["3012-UPLOADED"], 90, mark):
            raise Failed("the install script did not arrive over the console:\n" + vm.tail())
        mark = len(vm.text)
        vm.send("sh /tmp/3012-install.sh; echo 3012-DO\"\"NE-$?\n")
        hit = vm.wait(["3012-DONE-0", "3012-DONE-"], 60 * 60, mark)
        if hit != "3012-DONE-0":
            raise Failed(f"{label} install did not finish cleanly ({hit}):\n" + vm.tail())
        annotate("notice", f"{label} installed after {int(time.time() - START) // 60} minutes")
        # rebootFromDisk: take the disc out and reset inside the same QEMU.
        vm.command("eject", id="installcd", force=True)
        vm.command("system_reset")
        time.sleep(4)
        wait_for_key_login(vm, work, port, 20)
        verify(work, port, checks)
    finally:
        vm.stop()


HELPER_IDS = {"openwrt": "openwrt-armsr", "void": "void-glibc"}


def helper(work, port, key, guest):
    checks = {"openwrt": CHECKS_OPENWRT, "void": CHECKS_VOID}[guest]
    alpine(work, port, key, script=gen("helper-install", HELPER_IDS[guest], key), checks=checks, label=guest)


# MARK: - Cloud images (Debian 13, Ubuntu Minimal): cloud-init reads the app's seed on the first boot

def pattern_image(info):
    """Like VirtualMachineService.downloadCloudImage for a catalog entry with a file pattern (Alpine's cloud images):
    the newest matching file of the index page, checked against `<file>.sha512` (the bare digest)."""
    index = download(info["BASE"]).decode(errors="replace")
    names = re.findall('href="(' + info["PATTERN"] + ')"', index)
    if not names:
        raise Failed(f"no file matching {info['PATTERN']} at {info['BASE']}")
    def key(name):
        # Compared from the first digit (LinuxDistro.isOlder): Alpine renamed the series at 3.24.2.
        version = name[re.search(r"\d", name).start():]
        return [int(part) if part.isdigit() else part for part in re.split(r"(\d+)", version)]
    name = max(names, key=key)
    digest = download(info["BASE"] + name + ".sha512").decode().split()[0].lower()
    if not re.fullmatch(r"[0-9a-f]{128}", digest):
        raise Failed(f"invalid digest in {name}.sha512")
    return name, digest


def cloud(work, port, key, distro_id):
    info = distro_info(distro_id)
    if info.get("PATTERN"):
        info["FILE"], expected = pattern_image(info)
        log(f"{distro_id}: {info['FILE']}")
    else:
        if not info.get("FILE"):
            raise Failed(f"{distro_id}: no fixed file name in the catalog")
        sums = download(info["BASE"] + info["SUMS"]).decode()
        expected = next((line.split()[0].lower() for line in sums.splitlines()
                         if line.split() and line.split()[-1].lstrip("*").lstrip("./") == info["FILE"]), None)
        if not expected:
            raise Failed(f"{info['FILE']} is not in {info['SUMS']}")
    disk = f"{work}/disk.qcow2"
    download(info["BASE"] + info["FILE"], disk)
    digest = (hashlib.sha512 if len(expected) == 128 else hashlib.sha256)(open(disk, "rb").read()).hexdigest()
    if digest != expected:
        raise Failed(f"{info['FILE']} checksum mismatch")
    subprocess.run(["qemu-img", "resize", disk, "8G"], check=True, capture_output=True)
    seed = f"{work}/seed"
    os.makedirs(seed, exist_ok=True)
    open(f"{seed}/meta-data", "w").write(gen("cloud-meta-data", str(uuid.uuid4())))
    open(f"{seed}/user-data", "w").write(gen("cloud-user-data", key, info.get("FAMILY", "debian")))
    ready = gen("ready-marker")
    vm = VM(work, disk, "qcow2", port, seed=seed)
    try:
        last = time.time()
        deadline = time.time() + 90 * 60
        while ready not in vm.clean(0):
            if "3012-CLOUD-FAILED" in vm.clean(0):
                raise Failed("the first-boot script reported a failure:\n" + vm.tail())
            if vm.process.poll() is not None or time.time() > deadline:
                raise Failed("the first boot did not finish:\n" + vm.tail())
            if time.time() - last > 300:
                last = time.time()
                log("console: " + vm.tail(200).replace("\n", " | "))
            time.sleep(2)
        annotate("notice", f"{distro_id} configured after {int(time.time() - START) // 60} minutes")
        checks = CHECKS_ALPINE if info.get("FAMILY") == "alpine" else CHECKS
        wait_for_key_login(vm, work, port, 20)
        verify(work, port, checks)
        # Restart QEMU as a new process with the same disk, not merely a guest reset.
        vm.stop()
        vm = VM(work, disk, "qcow2", port)
        wait_for_key_login(vm, work, port, 20)
        verify(work, port, checks)
    finally:
        vm.stop()


def upstream_identity(guest):
    """Include the upstream checksum manifest; unavailable or invalid manifests must never hit a pass cache."""
    if guest == "dietpi":
        url = DIETPI + ".sha256"
    elif guest in ("alpine", "openwrt", "void"):
        url = ALPINE + "latest-releases.yaml"
    elif guest == "netboot":
        url = NETBOOT + "SHA256SUMS"
    else:
        info = distro_info(CLOUD_IDS[guest])
        if info.get("PATTERN"):
            name, digest = pattern_image(info)
            return info["BASE"] + name + "\n" + digest
        url = info["BASE"] + info["SUMS"]
    request = urllib.request.Request(url, headers={"User-Agent": "guest-boot-test"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            manifest = response.read(4 * 1024 * 1024 + 1)
    except OSError as error:
        raise Failed(f"cannot retrieve image identity from {url}: {error}") from error
    if len(manifest) > 4 * 1024 * 1024:
        raise Failed("image checksum manifest is too large")
    text = manifest.decode("utf-8")
    if guest in ("alpine", "openwrt", "void"):
        valid = any(re.search(r"flavor:\s*alpine-virt\s*$", block, re.M) and
                    re.search(r"sha256:\s*[0-9a-f]{64}\b", block, re.I)
                    for block in re.split(r"\n-", "\n" + text))
    elif guest == "dietpi":
        valid = bool(re.match(r"\s*[0-9a-f]{64}\b", text, re.I))
    else:
        filename = "netboot/mini.iso" if guest == "netboot" else distro_info(CLOUD_IDS[guest])["FILE"]
        valid = any(len(fields := line.split()) >= 2 and
                    re.fullmatch(r"[0-9a-fA-F]{64}|[0-9a-fA-F]{128}", fields[0]) and
                    fields[-1].lstrip("*").lstrip("./") == filename
                    for line in text.splitlines())
    if not valid:
        raise Failed(f"image checksum missing or invalid in {url}")
    return url + "\n" + hashlib.sha256(manifest).hexdigest()


def fingerprint(guest):
    """A digest of what the app sends to this guest. A guest whose scripts already passed is not booted again.
    Bump the number to force a new run after changing the test itself."""
    # Revision 2: every guest now also runs the real hooks and checks the 9p shares, so earlier passes do not count.
    revision = {"netboot": 2, "dietpi": 2, "alpine": 1, "debian13": 1, "ubuntu-minimal": 1, "alpine-tiny": 1,
                "openwrt": 1, "void": 1}[guest]
    if guest == "netboot":
        _, preseed, late, commands = netboot_files("http://server", "KEY")
        preseed = re.sub(r"(password(-again)? password) \S+", r"\1 X", preseed)
        parts = [preseed, late] + commands
    elif guest == "dietpi":
        parts = dietpi_launch("KEY")
    elif guest == "alpine":
        parts = [gen("alpine-install", "KEY")]
    elif guest in HELPER_IDS:
        parts = [gen("helper-install", HELPER_IDS[guest], "KEY")]
    else:
        parts = [gen("distro", CLOUD_IDS[guest]), gen("cloud-user-data", "KEY", distro_info(CLOUD_IDS[guest]).get("FAMILY", "debian"))]
    parts.append(gen("hooks", "CI"))
    # Sent to every terminal VM once it is ready (AlpineProvisioner → ProjectMapService.installGraphifyIfNeeded).
    parts.append(gen("graphify-install"))
    parts += [gen("toolchain-launch", system, "jq") for system in ("alpine", "debian", "ubuntu")]
    parts.append(upstream_identity(guest))
    # Cover host-side boot logic and helper-image configuration, not just generated text.
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
    for path in ("Sources/Services/VMGuestSetup.swift", "Sources/Services/VMGuestSSH.swift",
                 "Sources/Services/AlpineRuntimeService.swift", "Sources/Services/VirtualMachineService.swift",
                 "Sources/Services/QMPClient.swift", "Sources/Services/QEMUEngine.swift", ".github/workflows/linux-guests.yml",
                 "Tools/ci/scriptgen/main.swift"):
        with open(os.path.join(root, path), encoding="utf-8") as source:
            parts.append(source.read())
    # The test itself is part of what passed.
    parts.append(open(__file__, encoding="utf-8").read())
    return hashlib.sha256("\0".join([str(revision)] + parts).encode()).hexdigest()[:20]


# Guest names of the matrix → catalog ids (LinuxDistroCatalog.swift).
CLOUD_IDS = {"debian13": "debian-13", "ubuntu-minimal": "ubuntu-24.04-minimal", "alpine-tiny": "alpine-tiny"}
GUESTS = ["alpine", "dietpi", "debian13", "ubuntu-minimal", "alpine-tiny", "openwrt", "void", "netboot"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("guest", choices=GUESTS)
    parser.add_argument("--work")
    parser.add_argument("--fingerprint", action="store_true", help="print the digest of the guest's scripts and exit")
    arguments = parser.parse_args()
    if arguments.fingerprint:
        print(fingerprint(arguments.guest))
        return
    if not arguments.work:
        parser.error("--work is required")
    work = os.path.abspath(arguments.work)
    os.makedirs(work, exist_ok=True)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{work}/key"], check=True)
    key = open(f"{work}/key.pub").read().strip()
    try:
        if arguments.guest in CLOUD_IDS:
            cloud(work, 2222, key, CLOUD_IDS[arguments.guest])
        elif arguments.guest in HELPER_IDS:
            helper(work, 2222, key, arguments.guest)
        else:
            {"netboot": netboot, "dietpi": dietpi, "alpine": alpine}[arguments.guest](work, 2222, key)
    except Failed as failure:
        # The whole text in the log (an annotation keeps only its end), then the annotation.
        print(f"===== FAILURE ({arguments.guest}) =====\n{failure}\n===== END =====", flush=True)
        annotate("error", f"{arguments.guest}: {failure}")
        sys.exit(1)
    except Exception as failure:
        # Anything unforeseen is shown on the run page too, then reported with its traceback.
        annotate("error", f"{arguments.guest}: {type(failure).__name__}: {failure}")
        raise
    annotate("notice", f"{arguments.guest}: PASS after {int(time.time() - START) // 60} minutes")


if __name__ == "__main__":
    main()
