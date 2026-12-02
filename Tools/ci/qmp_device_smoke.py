#!/usr/bin/env python3
"""Seconds-long QMP/device probe, without an OS installation or firmware boot."""
import json
import os
import socket
import subprocess
import tempfile
import time


def probe(bus):
    with tempfile.TemporaryDirectory(prefix="qmp-device-") as work:
        for name in ("disk", "iso"):
            with open(os.path.join(work, name), "wb") as image:
                image.truncate(2 * 1024 * 1024)
        args = [os.environ.get("QEMU", "qemu-system-aarch64"), "-machine", "virt", "-cpu", "cortex-a76",
                "-m", "128", "-S", "-display", "none", "-nodefaults",
                "-drive", f"if=none,id=hd0,file={work}/disk,format=raw",
                "-device", "virtio-blk-pci,drive=hd0",
                "-drive", f"if=none,id=cd0,file={work}/iso,format=raw,media=cdrom,readonly=on",
                "-qmp", f"unix:{work}/q,server=on,wait=off"]
        args += (["-device", "virtio-scsi-pci,id=scsi0", "-device", "scsi-cd,bus=scsi0.0,drive=cd0,id=installcd"]
                 if bus == "scsi" else ["-device", "qemu-xhci,id=xhci", "-device",
                                        "usb-storage,bus=xhci.0,drive=cd0,id=installcd,removable=on"])
        process = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        connection = None
        try:
            for _ in range(100):
                connection = socket.socket(socket.AF_UNIX)
                try:
                    connection.connect(f"{work}/q")
                    break
                except OSError:
                    connection.close()
                    connection = None
                    if process.poll() is not None:
                        raise RuntimeError(process.stderr.read().decode())
                    time.sleep(0.02)
            assert connection is not None, "QMP socket absent"
            connection.settimeout(3)
            reader = connection.makefile("rb")
            assert "QMP" in json.loads(reader.readline())

            def command(name, arguments=None):
                connection.sendall((json.dumps({"execute": name, "arguments": arguments or {}, "id": name}) + "\n").encode())
                while True:
                    response = json.loads(reader.readline())
                    if response.get("id") == name:
                        assert "error" not in response, response
                        return response["return"]

            command("qmp_capabilities")
            assert not command("query-status")["running"]
            command("block_resize", {"device": "hd0", "size": 4 * 1024 * 1024})
            blocks = command("query-block")
            assert any(block["device"] == "cd0" and block["removable"] for block in blocks)
            command("eject", {"device": "cd0", "force": True})
            assert "inserted" not in next(block for block in command("query-block") if block["device"] == "cd0")
            command("system_reset")
            command("cont")
            assert command("query-status")["running"]
            command("quit")
            process.wait(timeout=3)
            print(f"PASS QMP capabilities, resize, eject, reset, cont and status ({bus})", flush=True)
        finally:
            if connection is not None:
                connection.close()
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=3)


if __name__ == "__main__":
    probe("scsi")
    probe("usb")
