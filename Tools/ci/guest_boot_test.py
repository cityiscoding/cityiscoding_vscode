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
    def __init__(self, work, disk, disk_format, port, iso=None):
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


def ssh(work, port, command, password=None, timeout=300):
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
        result = subprocess.run(argv + ["root@127.0.0.1", command], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, ""
    return result.returncode, (result.stdout + result.stderr).strip()


CHECKS = ("set -e; . /etc/os-release; echo \"$PRETTY_NAME\"; command -v git curl sudo tmux socat rsync >/dev/null; "
          "passwd -S root | grep -q '^root L'; sshd -T | grep -q '^maxsessions 64'; sshd -T | grep -q '^passwordauthentication no'; "
          "grep -q '^documents /documents 9p' /etc/fstab; modprobe 9pnet_virtio; df -h / | tail -1; echo checks-ok")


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


def verify(work, port):
    code, output = ssh(work, port, CHECKS)
    if code != 0 or "checks-ok" not in output:
        raise Failed("the installed system fails a check:\n" + output)
    annotate("notice", output)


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


def fingerprint(guest):
    """A digest of what the app sends to this guest. A guest whose scripts already passed is not booted again.
    Bump the number to force a new run after changing the test itself."""
    revision = {"netboot": 1, "dietpi": 1}[guest]
    if guest == "netboot":
        _, preseed, late, commands = netboot_files("http://server", "KEY")
        preseed = re.sub(r"(password(-again)? password) \S+", r"\1 X", preseed)
        parts = [preseed, late] + commands
    else:
        parts = dietpi_launch("KEY")
    return hashlib.sha256("\0".join([str(revision)] + parts).encode()).hexdigest()[:20]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("guest", choices=["netboot", "dietpi"])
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
        {"netboot": netboot, "dietpi": dietpi}[arguments.guest](work, 2222, key)
    except Failed as failure:
        annotate("error", f"{arguments.guest}: {failure}")
        sys.exit(1)
    except Exception as failure:
        # Anything unforeseen is shown on the run page too, then reported with its traceback.
        annotate("error", f"{arguments.guest}: {type(failure).__name__}: {failure}")
        raise
    annotate("notice", f"{arguments.guest}: PASS after {int(time.time() - START) // 60} minutes")


if __name__ == "__main__":
    main()
