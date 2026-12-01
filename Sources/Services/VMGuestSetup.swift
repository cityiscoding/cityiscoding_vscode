import Foundation

/// First-run installation of the terminal VM and the small hooks Cityiscoding keeps inside the guest.
///
/// The installer boots the ISO, logs in on the serial console and runs Alpine's own `setup-alpine` with an answer
/// file: the system is installed on `disk.img` (`setup-disk -m sys`, no swap), never left running from RAM. It then
/// adds this device's SSH key, a serial getty, the virtio-9p shares and the `claude` wrapper, powers off and boots the
/// installed disk. Every step is visible in the live console, where the user can also type if Alpine asks something.
@MainActor
public final class VMGuestSetup: ObservableObject {
    public static let shared = VMGuestSetup()

    public enum Phase: Equatable {
        case idle
        case booting
        case loggingIn
        case installing
        case rebooting
        case waitingForSSH
        case done
        case needsRelaunch
        case failed(String)

        public var isWorking: Bool {
            switch self {
            case .booting, .loggingIn, .installing, .rebooting, .waitingForSSH: return true
            default: return false
            }
        }
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var step = ""
    /// The setup screen is already open from the machine list, so the launch gate must not cover it.
    @Published public var externalSetupVisible = false

    private var listener: UUID?
    /// The last ~64 KB of console text, and how many UTF-8 bytes were dropped before it. Marks are absolute byte
    /// positions, so they stay valid after trimming (a long setup-alpine log used to make every later wait blind).
    private var transcript = ""
    private var dropped = 0
    private var task: Task<Void, Never>?

    private init() {}

    private var position: Int { dropped + transcript.utf8.count }

    // MARK: - Console "expect"

    private func startListening() {
        transcript = ""
        dropped = 0
        if let listener { VirtualMachineService.shared.removeConsoleListener(listener) }
        listener = VirtualMachineService.shared.addConsoleListener { [weak self] bytes in
            guard let self else { return }
            let text = ClaudeCodeSSHService.stripANSI(String(decoding: bytes, as: UTF8.self))
            self.transcript += text
            if self.transcript.utf8.count > 64 * 1024 {
                let kept = String(self.transcript.suffix(48 * 1024))
                self.dropped += self.transcript.utf8.count - kept.utf8.count
                self.transcript = kept
            }
        }
    }

    private func stopListening() {
        if let listener { VirtualMachineService.shared.removeConsoleListener(listener) }
        listener = nil
    }

    private func text(since mark: Int) -> String {
        let utf8 = transcript.utf8
        let local = max(0, mark - dropped)
        guard local < utf8.count else { return "" }
        return String(decoding: Array(utf8.dropFirst(local)), as: UTF8.self)
    }

    /// Waits until one of `needles` appears in the console output after `mark` (default: now).
    private func waitFor(_ needles: [String], timeout: TimeInterval, from mark: Int? = nil) async -> String? {
        let start = mark ?? position
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return nil }
            if !VirtualMachineService.shared.runState.isActive { return nil }
            let fresh = text(since: start)
            if let hit = needles.first(where: { fresh.contains($0) }) { return hit }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return nil
    }

    private func type(_ text: String) {
        VirtualMachineService.shared.sendToConsole(text)
    }

    /// Sends a file through the serial console as base64 (short lines, so the tty line limit is never reached).
    private func upload(_ content: String, to path: String) async -> Bool {
        let encoded = Data(content.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        type("cat > /tmp/3012.b64 <<'3012EOF'\n")
        for chunk in encoded.split(separator: "\n") {
            type(String(chunk) + "\n")
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        type("3012EOF\nbase64 -d /tmp/3012.b64 > \(path) && echo 3012-UP\"\"LOADED\n")
        return await waitFor(["3012-UPLOADED"], timeout: 90) != nil
    }

    // MARK: - Install

    public func cancel() {
        task?.cancel()
        task = nil
        stopListening()
        phase = .idle
        Task { await VirtualMachineService.shared.stop(force: true) }
    }

    /// Installs the system of `vm` (which has the ISO attached) onto its disk, then boots the disk.
    public func install(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking else { return }
        task = Task { await self.run(vm) }
    }

    /// Boots an already installed VM from its disk and waits for SSH (also used after an app restart).
    public func finishFromDisk(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking else { return }
        task = Task { await self.bootInstalled(vm) }
    }

    /// `message` plus QEMU's own reason when it stopped with an error.
    private func stopped(_ message: String) -> String {
        let detail = VirtualMachineService.shared.lastExitDetail
        return detail.isEmpty ? message : message + "\n" + detail
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        step = message
        stopListening()
    }

    private func run(_ vm: VirtualMachineConfig) async {
        switch vm.linuxDistro.kind {
        case .cloudImage:
            await runCloudImage(vm)
            return
        case .sshImage:
            await runSSHImage(vm)
            return
        case .netInstaller:
            await runNetInstall(vm)
            return
        case .alpineInstaller:
            break
        }
        let vms = VirtualMachineService.shared
        startListening()
        phase = .booting
        step = "Đang boot ISO (lần đầu có thể mất vài phút)…"
        do {
            try await vms.start(vm, bootInstaller: true)
        } catch {
            if !Task.isCancelled { fail(error.localizedDescription) }
            return
        }
        if Task.isCancelled { return }
        guard await waitFor(["login:"], timeout: 25 * 60) != nil else {
            fail(vms.runState.isActive ? "Không thấy dấu nhắc đăng nhập trên console sau 25 phút." : stopped("Máy ảo đã dừng khi đang boot ISO."))
            return
        }
        phase = .loggingIn
        step = "Đăng nhập root trên console…"
        let mark = position
        type("root\n")
        guard await waitFor(["# "], timeout: 120, from: mark) != nil else {
            fail("Không đăng nhập được root trên ISO.")
            return
        }
        type("stty -echo\n")
        try? await Task.sleep(nanoseconds: 500_000_000)

        phase = .installing
        step = "Đang cài Alpine vào ổ đĩa (setup-alpine, tải gói từ mạng)…"
        guard await upload(Self.installScript(publicKey: VMGuestSSH.shared.publicKeyLine), to: "/tmp/3012-install.sh") else {
            fail(vms.runState.isActive ? "Không chép được script cài đặt qua console (xem console)." : stopped("Máy ảo đã dừng khi đang cài."))
            return
        }
        let runMark = position
        type("sh /tmp/3012-install.sh; echo 3012-DO\"\"NE-$?\n")
        guard let done = await waitFor(["3012-DONE-0", "3012-DONE-"], timeout: 60 * 60, from: runMark) else {
            fail("Cài đặt chưa xong sau 60 phút (xem console).")
            return
        }
        guard done == "3012-DONE-0" else {
            fail("setup-alpine báo lỗi (xem console phía trên).")
            return
        }

        phase = .rebooting
        step = "Đã cài xong, đang khởi động lại từ ổ đĩa…"
        // The saved config may have been corrected by the start preflight (SSH port, RAM): build on it.
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        // Reset inside the running QEMU (no second engine start, no second JIT request).
        if await vms.rebootFromDisk() {
            // The installer's own sshd must be gone before the SSH wait below starts.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        } else {
            if !Task.isCancelled { fail("Hệ thống đã cài xong nhưng không xác nhận được lệnh khởi động lại từ ổ đĩa.") }
            return
        }
        if Task.isCancelled { return }
        await bootInstalled(installed)
    }

    /// Debian / Ubuntu cloud images need no installer: the first boot reads the cloud-init seed (SSH key, shares,
    /// base tools) and prints `CloudSeed.readyMarker` on the console when done.
    private func runCloudImage(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        let name = vm.linuxDistro.name
        startListening()
        phase = .booting
        step = "Đang khởi động \(name) lần đầu (tự cấu hình, thường mất 5–20 phút)…"
        do {
            try await vms.start(vm, bootInstaller: false)
        } catch {
            if !Task.isCancelled { fail(error.localizedDescription) }
            return
        }
        if Task.isCancelled { return }
        let stages = [("Cityiscoding: [1/4]", "Đang cấu hình SSH…"),
                      ("Cityiscoding: [2/4]", "Đang tắt dịch vụ nền nặng…"),
                      ("Cityiscoding: [3/4]", "Đang tạo thư mục chia sẻ…"),
                      ("Cityiscoding: [4/4]", "Đang cài sudo, git, tmux… (tải từ mạng)")]
        var seen = 0
        let mark = position
        let deadline = Date().addingTimeInterval(90 * 60)
        var emergencySince: Date?
        var didReset = false
        while true {
            if Task.isCancelled { return }
            let output = text(since: mark)
            if output.contains(CloudSeed.readyMarker) { break }
            // Emergency mode can also cancel cloud-init before it configured anything: one reset then retries.
            if output.contains("emergency mode") && emergencySince == nil { emergencySince = Date() }
            if !didReset, seen == 0, !output.contains("Cityiscoding: [0/4]"), let since = emergencySince,
               Date().timeIntervalSince(since) > 15 * 60 {
                didReset = true
                step = "\(name): khởi động lại một lần để cấu hình…"
                vms.resetMachine()
            }
            for (index, stage) in stages.enumerated() where index >= seen && output.contains(stage.0) {
                seen = index + 1
                phase = index >= 3 ? .installing : .loggingIn
                step = "\(name): " + stage.1
            }
            guard vms.runState.isActive else { fail(stopped("Máy ảo đã dừng khi đang cấu hình lần đầu.")); return }
            guard Date() < deadline else { fail("Cấu hình lần đầu chưa xong sau 90 phút (xem console)."); return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        await bootInstalled(installed)
    }

    /// DietPi has no cloud-init and its serial login is masked: the first boot is configured over its own SSH
    /// server with the image's published default password, which the script then locks.
    private func runSSHImage(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        let name = vm.linuxDistro.shortName
        startListening()
        phase = .booting
        step = "Đang khởi động \(name) lần đầu (nới phân vùng rồi tự khởi động lại, thường mất 5–15 phút)…"
        do {
            try await vms.start(vm, bootInstaller: false)
        } catch {
            if !Task.isCancelled { fail(error.localizedDescription) }
            return
        }
        let ssh = VMGuestSSH.shared
        let port = (vms.machines.first { $0.id == vm.id } ?? vm).sshPort
        // The script runs detached and logs to a file, so a dropped connection does not stop it.
        let script = GuestScripts.dietpiFirstBoot(publicKey: ssh.publicKeyLine)
        let encoded = Data(script.utf8).base64EncodedString()
        // Dropbear closes the connection on a command longer than 9000 bytes: the script goes over in pieces.
        let pieceLength = 4000
        let upload = stride(from: 0, to: encoded.count, by: pieceLength).map { start -> String in
            let piece = encoded.dropFirst(start).prefix(pieceLength)
            return "printf %s '\(piece)' \(start == 0 ? ">" : ">>") /root/cityiscoding-setup.b64"
        }
        let launch = """
        # A process number saved before a reboot may belong to something else: look at its command line.
        if ! grep -qa cityiscoding-setup "/proc/$(cat /root/cityiscoding-setup.pid 2>/dev/null)/cmdline" 2>/dev/null; then
          base64 -d /root/cityiscoding-setup.b64 > /root/cityiscoding-setup.sh
          nohup sh -c 'sh /root/cityiscoding-setup.sh; echo "cityiscoding-exit:$?"' > /root/cityiscoding-setup.log 2>&1 </dev/null &
          echo $! > /root/cityiscoding-setup.pid
        fi
        echo cityiscoding-started
        """
        let deadline = Date().addingTimeInterval(90 * 60)
        var started = false
        while true {
            if Task.isCancelled { return }
            guard vms.runState.isActive else { fail(stopped("Máy ảo đã dừng khi đang cấu hình lần đầu.")); return }
            guard Date() < deadline else { fail("Cấu hình lần đầu chưa xong sau 90 phút (xem console)."); return }
            if !started {
                let output = await ssh.runWithPassword(upload + [launch], user: "root", password: "dietpi", port: port)
                if output?.contains("cityiscoding-started") == true {
                    started = true
                    phase = .installing
                    step = "\(name): đang cấu hình…"
                } else if await ssh.connect(timeout: 5) != nil {
                    // The app's key already works: an earlier attempt had finished the switch to OpenSSH.
                    break
                }
            } else if let log = await ssh.runWithPassword(["tail -c 4000 /root/cityiscoding-setup.log"], user: "root",
                                                          password: "dietpi", port: port) {
                if log.contains(CloudSeed.readyMarker) { break }
                if log.contains("cityiscoding-exit:") {
                    let tail = log.split(separator: "\n").suffix(4).joined(separator: "\n")
                    fail("\(name): cấu hình lỗi. \(tail)")
                    return
                }
                if let line = log.split(separator: "\n").last(where: { !$0.isEmpty }) {
                    step = "\(name): " + String(line.replacingOccurrences(of: "Cityiscoding: ", with: "").prefix(160))
                }
            } else if await ssh.connect(timeout: 5) != nil {
                // The default password is locked once everything is in place.
                break
            }
            // Each look is a new SSH login: not too often on an emulated CPU.
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
        // Give the detached switch from Dropbear to OpenSSH its few seconds.
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        await bootInstalled(installed)
    }

    /// The Debian netboot ISO: the app starts the installer from GRUB's command line with a preseed address it
    /// serves itself, then waits. Questions the preseed does not cover can be answered in the live console.
    private func runNetInstall(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        let server = PreseedServer()
        defer { server.stop() }
        do {
            let port = try await server.start()
            // The VM reaches the app's loopback interface at 10.0.2.2.
            let base = "http://10.0.2.2:\(port)"
            server.files = ["/preseed.cfg": GuestScripts.netinstPreseed(server: base, rootPassword: UUID().uuidString),
                            "/late.sh": GuestScripts.netinstLateScript(publicKey: VMGuestSSH.shared.publicKeyLine)]
            startListening()
            phase = .booting
            step = "Đang boot bộ cài mạng Debian…"
            try await vms.start(vm, bootInstaller: true)
            guard await waitFor(["Graphical install"], timeout: 15 * 60, from: 0) != nil else {
                fail(vms.runState.isActive ? "Không thấy menu GRUB của bộ cài (xem console)." : stopped("Máy ảo đã dừng khi boot bộ cài."))
                return
            }
            let mark = position
            type("c")
            guard await waitFor(["grub>"], timeout: 120, from: mark) != nil else {
                fail("Không mở được dòng lệnh GRUB (xem console).")
                return
            }
            for command in GuestScripts.netinstGrubCommands(server: base) {
                // GRUB drops characters that arrive faster than it redraws.
                for character in command {
                    type(String(character))
                    try? await Task.sleep(nanoseconds: 40_000_000)
                }
                type("\n")
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            phase = .installing
            step = "Bộ cài Debian đang chạy tự động…"
            let stages = [("Configure the network", "Cấu hình mạng"), ("Loading additional components", "Tải thành phần bộ cài"),
                          ("Partition disks", "Chia ổ đĩa"), ("Installing the base system", "Cài hệ thống cơ bản (lâu nhất)"),
                          ("Select and install software", "Cài các gói cần thiết"),
                          ("Install the GRUB boot loader", "Cài trình khởi động"), ("Finishing the installation", "Hoàn tất")]
            let installStart = Date()
            let installMark = position
            var current = 0
            while true {
                if Task.isCancelled { return }
                let output = text(since: installMark)
                if output.contains(GuestScripts.netinstDoneMarker) { break }
                for (index, stage) in stages.enumerated() where index >= current && output.contains(stage.0) { current = index + 1 }
                let minutes = Int(Date().timeIntervalSince(installStart) / 60)
                if current > 0 {
                    step = "Bước \(current)/\(stages.count): \(stages[current - 1].1) · \(minutes) phút"
                    // "[!!]" heads the installer's questions: one the preseed did not answer needs the user.
                    if output.suffix(3000).contains("[!!]") { step += " · nếu đứng lâu, xem console (bộ cài đang hỏi)" }
                }
                guard vms.runState.isActive else { fail(stopped("Máy ảo đã dừng khi đang cài Debian.")); return }
                guard Date().timeIntervalSince(installStart) < 5 * 3600 else { fail("Cài đặt chưa xong sau 5 giờ (xem console)."); return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        } catch {
            if !Task.isCancelled { fail(error.localizedDescription) }
            return
        }
        // The installer unmounts and reboots by itself. The disc still comes first in the boot order, so its menu
        // returns: eject it and reset.
        phase = .rebooting
        step = "Đã cài xong, đang khởi động lại từ ổ đĩa…"
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        guard !Task.isCancelled else { return }
        guard await vms.rebootFromDisk() else {
            if !Task.isCancelled { fail("Hệ thống đã cài xong nhưng không xác nhận được lệnh khởi động lại từ ổ đĩa.") }
            return
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        guard !Task.isCancelled else { return }
        await bootInstalled(installed)
    }

    private func bootInstalled(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        if QEMUEngine.shared.requiresRelaunch {
            phase = .needsRelaunch
            step = "Hệ thống đã nằm trên ổ đĩa. Hãy đóng hẳn Cityiscoding rồi mở lại để khởi động máy ảo từ ổ đĩa."
            stopListening()
            return
        }
        if listener == nil { startListening() }
        phase = .waitingForSSH
        step = "Đang khởi động từ ổ đĩa và chờ SSH…"
        if !vms.runState.isActive {
            do {
                try await vms.start(vm, bootInstaller: false)
            } catch {
                if QEMUEngine.shared.requiresRelaunch {
                    phase = .needsRelaunch
                    step = "Hệ thống đã nằm trên ổ đĩa. Hãy đóng hẳn Cityiscoding rồi mở lại để khởi động máy ảo từ ổ đĩa."
                } else {
                    fail(error.localizedDescription)
                }
                return
            }
        }
        guard await VMGuestSSH.shared.connect(timeout: 15 * 60) != nil else {
            fail("Máy ảo đã boot từ ổ đĩa nhưng chưa SSH được: \(VMGuestSSH.shared.status)")
            return
        }
        guard !Task.isCancelled else { return }
        guard await AlpineRuntimeService.shared.prepare(), !Task.isCancelled else {
            if !Task.isCancelled { fail("Máy ảo đã kết nối nhưng thư mục chia sẻ chưa sẵn sàng.") }
            return
        }
        stopListening()
        phase = .done
        step = "Máy ảo sẵn sàng."
    }

    // MARK: - Guest scripts

    /// Runs on the live ISO as root. Uses Alpine's own installer; only the answers come from Cityiscoding.
    nonisolated static func installScript(publicKey: String) -> String {
        """
        #!/bin/sh
        # Cityiscoding first-run install: Alpine from the ISO onto /dev/vda (sys mode, data on disk, no swap).
        set -u
        cat > /tmp/3012-answers <<'EOF'
        KEYMAPOPTS="us us"
        HOSTNAMEOPTS=cityiscoding-vm
        DEVDOPTS=mdev
        INTERFACESOPTS="auto lo
        iface lo inet loopback

        auto eth0
        iface eth0 inet dhcp
        "
        DNSOPTS="-n 10.0.2.3"
        TIMEZONEOPTS="UTC"
        PROXYOPTS=none
        APKREPOSOPTS="-1 -c"
        USEROPTS=none
        SSHDOPTS=openssh
        NTPOPTS=none
        DISKOPTS="-m sys -s 0 /dev/vda"
        LBUOPTS=none
        APKCACHEOPTS=none
        EOF
        echo "ROOTSSHKEY=\\"\(publicKey)\\"" >> /tmp/3012-answers
        export ERASE_DISKS=/dev/vda
        setup-alpine -e -f /tmp/3012-answers || exit 1

        # Post-install on the new root filesystem.
        ROOTDEV=$(blkid | grep '^/dev/vda' | grep 'TYPE="ext4"' | cut -d: -f1 | head -n 1)
        ESPDEV=$(blkid | grep '^/dev/vda' | grep 'TYPE="vfat"' | cut -d: -f1 | head -n 1)
        [ -n "$ROOTDEV" ] || { echo "Không tìm thấy phân vùng hệ thống"; exit 2; }
        mkdir -p /tmp/r && mount "$ROOTDEV" /tmp/r || exit 3
        mkdir -p /tmp/r/root/.ssh
        grep -qF '\(publicKey)' /tmp/r/root/.ssh/authorized_keys 2>/dev/null || echo '\(publicKey)' >> /tmp/r/root/.ssh/authorized_keys
        chmod 700 /tmp/r/root/.ssh; chmod 600 /tmp/r/root/.ssh/authorized_keys
        grep -q '^ttyAMA0' /tmp/r/etc/inittab || echo 'ttyAMA0::respawn:/sbin/getty -L 0 ttyAMA0 vt100' >> /tmp/r/etc/inittab
        grep -q '^ttyAMA0$' /tmp/r/etc/securetty 2>/dev/null || echo ttyAMA0 >> /tmp/r/etc/securetty
        printf 'UseDNS no\\nAcceptEnv LANG LC_* A3012_*\\n' >> /tmp/r/etc/ssh/sshd_config
        mkdir -p /tmp/r/documents /tmp/r/opt/3012-ext
        for m in 9pnet_virtio 9p; do grep -qx "$m" /tmp/r/etc/modules || echo "$m" >> /tmp/r/etc/modules; done
        grep -q ' /documents 9p ' /tmp/r/etc/fstab || cat >> /tmp/r/etc/fstab <<'EOF'
        documents /documents 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail 0 0
        ext3012 /opt/3012-ext 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail 0 0
        EOF
        umount /tmp/r
        # UEFI fallback path, so the disk boots even if the firmware forgets its boot entry.
        if [ -n "$ESPDEV" ]; then
          mkdir -p /tmp/esp && mount "$ESPDEV" /tmp/esp && {
            F=$(find /tmp/esp -iname 'grubaa64.efi' | head -n 1)
            if [ -n "$F" ] && [ ! -e /tmp/esp/EFI/BOOT/BOOTAA64.EFI ]; then mkdir -p /tmp/esp/EFI/BOOT; cp "$F" /tmp/esp/EFI/BOOT/BOOTAA64.EFI; fi
            umount /tmp/esp
          }
        fi
        sync
        echo "Cityiscoding: cài đặt xong"
        exit 0
        """
    }

    /// Hooks refreshed over SSH after every boot (idempotent, see `GuestScripts.hooks`): shares mounted, starting
    /// folder for terminal tabs, package-command shims, swap and npm settings.
    @discardableResult
    public static func refreshGuestHooks() async -> Bool {
        let vms = VirtualMachineService.shared
        let id = vms.runningID
        let name = vms.primary?.name ?? "Alpine"
        guard !Task.isCancelled, vms.runState.isActive else { return false }
        let result = await VMGuestSSH.shared.run(GuestScripts.hooks(vmName: name), timeout: 240)
        guard result.code == 0, !Task.isCancelled, vms.runningID == id, vms.runState.isActive else { return false }
        // The share check is advisory: a 9p hiccup shows a warning (via shareStatus) but must not make the terminal
        // unusable — the hooks already ran, so the machine is ready and the user can still work in the disk folder.
        await vms.checkShares(retry: false)
        guard !Task.isCancelled, vms.runningID == id, vms.runState.isActive else { return false }
        vms.markGuestHooksReady()
        return true
    }
}
