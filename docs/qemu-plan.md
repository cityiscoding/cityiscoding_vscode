# QEMU virtual machines in 3012 (UTM-style)

Goal: boot a real ISO (Alpine, Debian, …) in a virtual machine whose hard disk is a file on the iPhone, like UTM.
The existing Alpine terminal stays on iSH. iSH emulates Linux system calls and has no kernel, so it can never boot
an ISO. QEMU emulates a whole PC / ARM board, kernel included.

## Constraints

- **JIT**: QEMU translates guest code with TCG and needs writable+executable memory for speed. Without JIT only the
  TCI interpreter works (UTM SE), which is several times slower. 3012 already detects JIT
  (`JITStatusService`, StikDebug / TrollStore). On iOS 26 devices with TXM, JIT is more limited.
- **No fork/exec on iOS**: QEMU has to run in-process as a library. UTM builds its QEMU fork (`utmapp/qemu`) as
  `qemu-<arch>-softmmu.framework` and calls its entry points from a thread. When QEMU exits, the hosting
  process has to survive it.
- **Size**: one system emulator plus its dependencies (glib, pixman, slirp, spice, …) adds tens of MB per
  architecture. Step 1 measures the exact number.
- **License**: QEMU is GPL-2.0. Shipping its binaries means publishing the source of the exact build (UTM's fork is
  public) and keeping the license texts. UTM itself is Apache-2.0.

## Probe results (run 45305313540, UTM v5.0.9-2)

- Every `qemu-<arch>-softmmu.framework` is arm64 with minimum iOS 15.0 (matches 3012's deployment target).
  Each exports `qemu_init`, `qemu_main_loop` and `qemu_cleanup`.
- Shipping x86_64 + aarch64 with every dependency:
  - JIT build: **80.4 MB** (x86_64 24.8 MB, aarch64 30.3 MB, plus glib, pixman, slirp, spice-server and
    gstreamer). No dependency is missing.
  - SE (TCI, no JIT) build: **403 MB**, because each emulator alone is ~190 MB. Too large for the default IPA.
- Firmware files are in `UTM.app/qemu/` (`bios-256k.bin`, `edk2-aarch64-code.fd`, …).

## Steps

1. **Done in this build.**
   - `Engine/qemu/utm.lock` pins UTM v5.0.9-2 (JIT and SE IPAs with GitHub's SHA-256 digests).
   - `.github/workflows/qemu-engine.yml` downloads both IPAs, verifies them and lists the QEMU frameworks,
     their exported entry points and firmware files. It also computes the dependency closure for x86_64 and
     aarch64 (`Engine/qemu/closure.py`) and uploads the result as the `qemu-engine-jit` / `qemu-engine-se`
     artifacts.
   - In the app, terminal ➕ → “Máy ảo QEMU” manages VMs. Each VM is a `Documents/VMs/<name>.3012vm/` folder
     holding `config.json`, a sparse raw `disk.img` and the imported `installer.iso`. The screen shows the
     QEMU command line, which is headless: serial console and QMP go over unix sockets. Start is disabled
     because the engine is not embedded yet, and the screen says so.
2. **Embed the engine.**
   - Copy the closure for one architecture from the step-1 artifact into the IPA's `Frameworks/` in
     `build-ipa.yml`, behind an opt-in flag at first.
   - Load the framework with `dlopen` and run QEMU's entry points (names come from the probe report) on a
     thread with a large stack.
   - Bridge the serial socket to a SwiftTerm tab and send `quit` / `system_powerdown` over QMP.
   - Test Alpine virt x86_64 on a real device, with and without JIT.
3. **Polish.**
   - qcow2 images, which need `qemu-img` from the same build, and snapshots.
   - Shared folder for `/workspace` (virtio-9p if the build has it).
   - Keep the VM running in the background with the existing keep-alive.
   - Export / import a VM folder as one file.
