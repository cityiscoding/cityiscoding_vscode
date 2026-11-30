# QEMU virtual machines in Cityiscoding (UTM-style)

Goal: boot a real ISO (Alpine, Debian, …) in a virtual machine whose hard disk is a file on the iPhone, like UTM.
Since step 2 this VM **is** the terminal: iSH (which emulates Linux system calls and has no kernel, so it can never
boot an ISO) is no longer booted when the build embeds QEMU.

## Constraints

- **JIT**: QEMU translates guest code with TCG and needs writable+executable memory for speed. Without JIT only the
  TCI interpreter works (UTM SE), which is several times slower. Cityiscoding already detects JIT
  (`JITStatusService`, StikDebug / TrollStore). On iOS 26 devices with TXM, JIT is more limited.
- **No fork/exec on iOS**: QEMU has to run in-process as a library. UTM builds its QEMU fork (`utmapp/qemu`) as
  `qemu-<arch>-softmmu.framework` and calls its entry points from a thread. When QEMU exits, the hosting
  process has to survive it.
- **Size**: one system emulator plus its dependencies (glib, pixman, slirp, spice, …) adds tens of MB per
  architecture. Step 1 measures the exact number.
- **License**: QEMU is GPL-2.0. Shipping its binaries means publishing the source of the exact build (UTM's fork is
  public) and keeping the license texts. UTM itself is Apache-2.0.

## Probe results (run 45305313540, UTM v5.0.9-2)

- Every `qemu-<arch>-softmmu.framework` is arm64 with minimum iOS 15.0 (matches Cityiscoding's deployment target).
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
2. **Embed the engine — done in this build (not yet verified on a device).**
   - `Engine/qemu/embed.sh` (called by `build-ipa.yml` before signing) copies `qemu-aarch64-softmmu` and its whole
     dependency closure from the pinned UTM JIT IPA into `Cityiscoding.app/Frameworks`, plus `edk2-aarch64-code.fd` /
     `edk2-arm-vars.fd` into `Cityiscoding.app/qemu`. The download is cached per `utm.lock`.
   - `QEMUEngine` dlopens the framework and runs `qemu_init` / `qemu_main_loop` / `qemu_cleanup` on a 64 MB-stack
     thread. An `atexit` handler turns QEMU's `exit()` into `pthread_exit` of that thread (UTMProcess.m does the
     same); after such an exit a new start needs an app restart, after a clean stop the framework is unloaded.
   - `VirtualMachineService`: aarch64 `virt` + GICv3, Cortex-A72 (no pointer-auth/SVE emulation, which is slow in
     TCG), multi-threaded TCG, `split-wx=on` when JIT comes from a debugger, virtio-blk (`cache=writeback`,
     discard), virtio-rng, virtio-net with `hostfwd 127.0.0.1:<sshPort> → 22`, virtio-9p shares
     (`workspace`, `documents`, `ext3012` → same guest paths as before) when the build has 9p, serial console and
     QMP on unix sockets. RAM / CPU / TB-cache defaults follow the device.
   - First-run setup (`VMSetupView`, mandatory, `VMSetupGate`): download + SHA-256-check the Alpine virt aarch64 ISO
     (or pick one), then `VMGuestSetup` logs in on the serial console and runs `setup-alpine` with an answer file
     (`setup-disk -m sys`, no swap): the system lives on `disk.img`. It adds the device key, a ttyAMA0 getty,
     `AcceptEnv A3012_*`, fstab 9p entries and a UEFI fallback loader, powers off and boots the disk.
   - `VMGuestSSH` (Citadel to 127.0.0.1) backs `AlpineRuntimeService` in VM mode: terminal tabs are SSH PTYs, other
     processes (extension host, agent commands, provisioner) SSH exec channels behind the same `AlpineProcess`.
   - JIT is required. Devices without JIT cannot run the VM (the TCI build is ~190 MB per architecture).
3. **Polish.**
   - qcow2 images, which need `qemu-img` from the same build, and snapshots.
   - Shared folder for `/workspace` (virtio-9p if the build has it).
   - Keep the VM running in the background with the existing keep-alive.
   - Export / import a VM folder as one file.
