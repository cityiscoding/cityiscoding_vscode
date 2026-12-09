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

    @Published public private(set) var phase: Phase = .idle {
        didSet {
            if phase != oldValue {
                let label: String
                switch phase {
                case .idle: label = "idle"
                case .booting: label = "booting"
                case .loggingIn: label = "loggingIn"
                case .installing: label = "installing"
                case .rebooting: label = "rebooting"
                case .waitingForSSH: label = "waitingForSSH"
                case .done: label = "done"
                case .needsRelaunch: label = "needsRelaunch"
                case .failed: label = "failed"
                }
                AppDiagnosticLog.shared.record("setup", "Phase: \(label)")
            }
        }
    }
    @Published public private(set) var step = "" {
        didSet {
            if step != oldValue {
                lastActivityAt = Date()
                let safeStage: String
                if step.contains("SSH…") || step.contains("SSH key") { safeStage = "configure SSH" }
                else if step.contains("dịch vụ nền") { safeStage = "disable background services" }
                else if step.contains("chia sẻ") { safeStage = "configure shared folders" }
                else if step.contains("sudo, git, tmux") { safeStage = "install native apt packages" }
                else if step.contains("Bước "), let stage = step.split(separator: "·").first {
                    safeStage = String(stage.prefix(100))
                } else { safeStage = "phase activity" }
                AppDiagnosticLog.shared.record("setup", "Stage: \(safeStage)")
            }
        }
    }
    @Published public private(set) var startedAt: Date?
    @Published public private(set) var lastActivityAt: Date?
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
        listener = VirtualMachineService.shared.addConsoleListener(rendering: false) { [weak self] bytes in
            guard let self else { return }
            let text = ClaudeCodeSSHService.stripANSI(String(decoding: bytes, as: UTF8.self))
            if !text.isEmpty { self.lastActivityAt = Date() }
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
            if VirtualMachineService.shared.startupFailure != nil { return nil }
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
            if Task.isCancelled { return false }
            type(String(chunk) + "\n")
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        type("3012EOF\nbase64 -d /tmp/3012.b64 > \(path) && echo 3012-UP\"\"LOADED\n")
        return await waitFor(["3012-UPLOADED"], timeout: 90) != nil
    }

    // MARK: - Install

    public func cancel() {
        guard phase.isWorking else { return }
        task?.cancel()
        stopListening()
        phase = .idle
        let previous = task
        task = Task {
            await previous?.value
            await VirtualMachineService.shared.stop(force: true)
            self.task = nil
        }
    }

    /// A VM switch while an install runs: the install is abandoned (its disk is redone next time) and its task has
    /// ended before the caller stops QEMU. Before, the install kept waiting on a VM that was going away.
    public func abandonForSwitch() async {
        guard phase.isWorking || task != nil else { return }
        AppDiagnosticLog.shared.record("setup", "install abandoned for a VM switch", level: "warning")
        let previous = task
        previous?.cancel()
        stopListening()
        phase = .idle
        step = ""
        desktopInstallID = nil
        await previous?.value
        task = nil
    }

    /// Installs the system of `vm` (which has the ISO attached) onto its disk, then boots the disk.
    public func install(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking, task == nil else { return }
        startedAt = Date()
        lastActivityAt = startedAt
        desktopFailed = false
        task = Task { await self.run(vm); if !Task.isCancelled { self.task = nil } }
    }

    /// Boots an already installed VM from its disk and waits for SSH (also used after an app restart).
    public func finishFromDisk(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking, task == nil else { return }
        startedAt = Date()
        lastActivityAt = startedAt
        task = Task { await self.bootInstalled(vm); if !Task.isCancelled { self.task = nil } }
    }

    /// `message` plus QEMU's own reason when it stopped with an error.
    private func stopped(_ message: String) -> String {
        let detail = VirtualMachineService.shared.lastExitDetail
        return detail.isEmpty ? message : message + "\n" + detail
    }

    private func fail(_ message: String) {
        guard !Task.isCancelled else { return }
        let detail = VirtualMachineService.shared.startupFailure ?? message
        phase = .failed(detail)
        step = detail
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
        case .alpineInstaller, .helperInstaller:
            break
        }
        let helper = vm.linuxDistro.kind == .helperInstaller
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
        step = helper
            ? "Đang cài \(vm.linuxDistro.name) vào ổ đĩa từ ISO Alpine (tải ảnh chính thức, OpenSSH, thư mục chia sẻ)…"
            : "Đang cài Alpine vào ổ đĩa (setup-alpine, tải gói từ mạng)…"
        guard await upload(Self.installScript(for: vm.linuxDistro, publicKey: VMGuestSSH.shared.publicKeyLine), to: "/tmp/3012-install.sh") else {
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
            fail(helper ? "Script cài \(vm.linuxDistro.name) báo lỗi (dòng \"Cityiscoding: LỖI\" trên console)." : "setup-alpine báo lỗi (xem console phía trên).")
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
            if output.contains(CloudSeed.failedMarker) {
                fail("\(name): cấu hình lần đầu thất bại (apt/sudo); kiểm tra console và mạng. Ổ đĩa được giữ lại.")
                return
            }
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
            if let error = vms.startupFailure { fail(error); return }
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
        let waitingSince = Date()
        var loggedSSHWait = false
        var started = false
        while true {
            if Task.isCancelled { return }
            if let error = vms.startupFailure { fail(error); return }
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
                } else {
                    // Normal for the first minutes: DietPi is still booting and its SSH server is not up yet. Until
                    // 8.7.1 the raw SSH error was the progress line ("Không SSH được vào máy ảo: The operation…"),
                    // which read as a failure. The error is shown only after a long wait, and logged once.
                    let waited = Int(Date().timeIntervalSince(waitingSince))
                    if waited >= 600 {
                        step = "\(name): vẫn chưa mở được SSH sau \(waited / 60) phút (\(ssh.status)). Xem console bên dưới."
                        if !loggedSSHWait {
                            loggedSSHWait = true
                            AppDiagnosticLog.shared.record("setup", "\(name) first boot: no SSH after \(waited) s: \(ssh.status)", level: "warning")
                        }
                    } else {
                        step = "\(name): đang chờ máy ảo mở SSH để cấu hình (đã \(waited) giây, lần đầu thường 1–5 phút)…"
                    }
                }
            } else if let log = await ssh.runWithPassword(["tail -c 60000 /root/cityiscoding-setup.log"], user: "root",
                                                          password: "dietpi", port: port) {
                if log.contains(CloudSeed.readyMarker) { break }
                if log.contains("cityiscoding-exit:") {
                    let tail = log.split(separator: "\n").suffix(4).joined(separator: "\n")
                    fail("\(name): cấu hình lỗi. \(tail)")
                    return
                }
                if let current = Self.firstBootStep(log) { step = "\(name): " + current }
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

    /// The progress line of a DietPi first boot from the end of its log: the script's own "Cityiscoding: …" step,
    /// or a count of apt's work after it ("Giải nén 12/31 · git"). Until 8.7.9 it was apt's last raw line, which
    /// the row cut mid-word ("Unpacking libedit2:arm6"). Nil while the log is empty.
    nonisolated static func firstBootStep(_ log: String) -> String? {
        // apt without a terminal separates its messages with \r.
        let lines = log.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = lines.last else { return nil }
        let own = lines.lastIndex { $0.hasPrefix("Cityiscoding: ") }
        if own == lines.count - 1 { return String(last.dropFirst("Cityiscoding: ".count).prefix(160)) }
        var progress = PackageProgress()
        progress.consume(lines[((own ?? -1) + 1)...].joined(separator: "\n") + "\n")
        // Counts need apt's "N newly installed" line; without it (cut off the tail) the raw line is shown.
        if progress.total > 0 || progress.stage == .updatingLists || progress.stage == .configuring {
            return progress.summary
        }
        return String(last.prefix(160))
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
                if let error = vms.startupFailure { fail(error); return }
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

    // MARK: - Desktop VM: unattended Debian

    /// The desktop VM being installed by `installDesktop` (its screen shows the progress), nil otherwise.
    @Published public private(set) var desktopInstallID: UUID?
    /// The last failure came from a desktop install: the terminal VM's setup gate must not open for it.
    @Published public private(set) var desktopFailed = false

    /// The installer discs the app installs unattended as a desktop.
    enum DesktopInstaller { case debianNetinst, alpine }

    static func desktopInstaller(_ vm: VirtualMachineConfig) -> DesktopInstaller? {
        guard vm.mode == .desktop, vm.desktopOS == .linux, !vm.installed, vm.hasInstaller else { return nil }
        let name = (vm.installerName ?? "").lowercased()
        if name.hasPrefix("debian-") && name.contains("netinst") { return .debianNetinst }
        if name.hasPrefix("alpine-") && name.hasSuffix(".iso") { return .alpine }
        return nil
    }

    /// A graphical Linux VM that still boots a Debian netinst or Alpine disc: the app installs it without questions.
    public static func canAutoInstallDesktop(_ vm: VirtualMachineConfig) -> Bool { desktopInstaller(vm) != nil }

    /// Starts `vm` from its Debian CD and installs a light Xfce desktop unattended (user, auto-login, the iPhone
    /// shares), then boots it from the disk. Returns once QEMU runs (the caller opens the screen) or failed to start.
    public func installDesktop(_ vm: VirtualMachineConfig) async -> Bool {
        guard !phase.isWorking, task == nil, let kind = Self.desktopInstaller(vm) else { return false }
        let vms = VirtualMachineService.shared
        if kind == .alpine {
            startedAt = Date()
            lastActivityAt = startedAt
            desktopInstallID = vm.id
            desktopFailed = false
            startListening()
            phase = .booting
            step = "Đang boot ISO Alpine (máy ảo giao diện)…"
            do {
                try await vms.start(vm, bootInstaller: true)
            } catch {
                fail(error.localizedDescription)
                desktopInstallID = nil
                desktopFailed = true
                return false
            }
            task = Task { await self.runDesktopAlpineInstall(vm); self.finishDesktopTask(vm) }
            return true
        }
        let server = PreseedServer()
        let base: String
        do {
            let port = try await server.start()
            base = "http://10.0.2.2:\(port)"
        } catch {
            fail("Không mở được máy chủ preseed: \(error.localizedDescription)")
            return false
        }
        let password = UUID().uuidString
        server.files = ["/preseed.cfg": GuestScripts.netinstDesktopPreseed(server: base, userPassword: password),
                        "/late.sh": GuestScripts.netinstDesktopLateScript,
                        "/shares.sh": GuestScripts.desktopShares]
        startedAt = Date()
        lastActivityAt = startedAt
        desktopInstallID = vm.id
        desktopFailed = false
        startListening()
        phase = .booting
        step = "Đang boot đĩa cài Debian (máy ảo giao diện)…"
        do {
            try await vms.start(vm, bootInstaller: true)
        } catch {
            server.stop()
            fail(error.localizedDescription)
            desktopInstallID = nil
            desktopFailed = true
            return false
        }
        task = Task {
            await self.runDesktopNetInstall(vm, server: base)
            server.stop()
            self.finishDesktopTask(vm)
        }
        return true
    }

    private func finishDesktopTask(_ vm: VirtualMachineConfig) {
        if !Task.isCancelled { task = nil }
        if case .failed = phase { desktopFailed = true }
        guard phase == .done else { desktopInstallID = nil; return }
        // The "done" card stays over the new desktop for a short while only.
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if self.desktopInstallID == vm.id, self.phase == .done { self.desktopInstallID = nil }
        }
    }

    /// Alpine ISO: the terminal install (setup-alpine) plus Xfce, written over the serial console like the terminal
    /// VM's install; the desktop needs no SSH, so the end is a reset into the installed system.
    private func runDesktopAlpineInstall(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        guard await waitFor(["login:"], timeout: 25 * 60) != nil else {
            fail(vms.runState.isActive ? "Không thấy dấu nhắc đăng nhập trên console sau 25 phút." : stopped("Máy ảo đã dừng khi đang boot ISO."))
            return
        }
        phase = .loggingIn
        step = "Đăng nhập root trên console…"
        let mark = position
        type("root\n")
        guard await waitFor(["# "], timeout: 120, from: mark) != nil else { fail("Không đăng nhập được root trên ISO."); return }
        type("stty -echo\n")
        try? await Task.sleep(nanoseconds: 500_000_000)
        phase = .installing
        step = "Đang cài Alpine + Xfce vào ổ đĩa (tải gói từ mạng, có thể mất 1–2 giờ)…"
        guard await upload(GuestScripts.alpineDesktopInstall(publicKey: VMGuestSSH.shared.publicKeyLine), to: "/tmp/3012-install.sh") else {
            fail(vms.runState.isActive ? "Không chép được script cài đặt qua console (xem console)." : stopped("Máy ảo đã dừng khi đang cài."))
            return
        }
        let runMark = position
        let installStart = Date()
        type("sh /tmp/3012-install.sh; echo 3012-DO\"\"NE-$?\n")
        var desktopStage = false
        var done: String?
        while done == nil {
            if Task.isCancelled { return }
            if let error = vms.startupFailure { fail(error); return }
            guard vms.runState.isActive else { fail(stopped("Máy ảo đã dừng khi đang cài.")); return }
            let output = text(since: runMark)
            if output.contains("3012-DONE-0") { done = "3012-DONE-0" } else if output.contains("3012-DONE-") { done = "failed" }
            if !desktopStage, output.contains("[2/2]") { desktopStage = true }
            let minutes = Int(Date().timeIntervalSince(installStart) / 60)
            step = (desktopStage ? "Bước 2/2: cài giao diện Xfce" : "Bước 1/2: cài Alpine vào ổ đĩa") + " · \(minutes) phút"
            guard Date().timeIntervalSince(installStart) < 4 * 3600 else { fail("Cài đặt chưa xong sau 4 giờ (xem console)."); return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard done == "3012-DONE-0" else {
            fail(desktopStage ? "Cài giao diện Xfce thất bại (dòng \"Cityiscoding: LỖI\" trên console). Hệ thống cơ bản đã nằm trên ổ đĩa."
                              : "setup-alpine báo lỗi (xem console).")
            return
        }
        phase = .rebooting
        step = "Đã cài xong, đang khởi động Xfce từ ổ đĩa…"
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        guard !Task.isCancelled else { return }
        guard await vms.rebootFromDisk() else {
            if !Task.isCancelled { fail("Đã cài xong nhưng không khởi động lại được từ ổ đĩa: bấm nút nguồn › Khởi động lại.") }
            return
        }
        stopListening()
        step = "Xong: Alpine Xfce tự đăng nhập (người dùng \(GuestScripts.desktopUser), không mật khẩu); dự án ở ~/Cityiscoding."
        phase = .done
        AppDiagnosticLog.shared.record("setup", "desktop Alpine installed in \(minutes(since: installStart)) min")
    }

    private func minutes(since date: Date) -> Int { Int(Date().timeIntervalSince(date) / 60) }

    private func runDesktopNetInstall(_ vm: VirtualMachineConfig, server: String) async {
        let vms = VirtualMachineService.shared
        // The GRUB menu reaches the serial console through the firmware; if it does not within a few minutes the
        // install is left to the screen (nothing typed blindly).
        guard await waitFor(["Graphical install", "Install"], timeout: 8 * 60, from: 0) != nil else {
            fail(vms.runState.isActive
                 ? "Không thấy menu GRUB trên console: hãy cài trên màn hình máy ảo (chọn Install, giao diện Xfce)."
                 : stopped("Máy ảo đã dừng khi boot đĩa cài."))
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let mark = position
        type("c")
        guard await waitFor(["grub>"], timeout: 120, from: mark) != nil else {
            fail("GRUB không nhận phím từ console: hãy cài trên màn hình máy ảo (chọn Install, giao diện Xfce).")
            return
        }
        func typeSlowly(_ command: String) async {
            // GRUB drops characters that arrive faster than it redraws.
            for character in command {
                type(String(character))
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            type("\n")
        }
        var chosen: (String, String)?
        for (kernel, initrd) in GuestScripts.netinstCDKernels {
            let probe = position
            await typeSlowly("ls \(kernel)")
            guard await waitFor(["grub>"], timeout: 30, from: probe) != nil else { continue }
            if !text(since: probe).contains("not found") { chosen = (kernel, initrd); break }
        }
        guard let picked = chosen else {
            fail("Đĩa cài không có kernel ở vị trí quen thuộc: hãy cài trên màn hình máy ảo.")
            return
        }
        for command in GuestScripts.netinstDesktopGrubCommands(server: server, kernel: picked.0, initrd: picked.1) {
            await typeSlowly(command)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        phase = .installing
        step = "Bộ cài Debian đang chạy tự động (Xfce nhẹ, tự đăng nhập, thư mục chung)…"
        let stages = [("Configure the network", "Cấu hình mạng"), ("Loading additional components", "Tải thành phần bộ cài"),
                      ("Partition disks", "Chia ổ đĩa"), ("Installing the base system", "Cài hệ thống cơ bản"),
                      ("Select and install software", "Cài giao diện Xfce (lâu nhất)"),
                      ("Install the GRUB boot loader", "Cài trình khởi động"), ("Finishing the installation", "Hoàn tất")]
        let installStart = Date()
        let installMark = position
        var current = 0
        while true {
            if Task.isCancelled { return }
            if let error = vms.startupFailure { fail(error); return }
            let output = text(since: installMark)
            if output.contains(GuestScripts.netinstDoneMarker) { break }
            for (index, stage) in stages.enumerated() where index >= current && output.contains(stage.0) { current = index + 1 }
            let minutes = Int(Date().timeIntervalSince(installStart) / 60)
            if current > 0 {
                step = "Bước \(current)/\(stages.count): \(stages[current - 1].1) · \(minutes) phút"
                if output.suffix(3000).contains("[!!]") { step += " · nếu đứng lâu, xem console (bộ cài đang hỏi)" }
            }
            guard vms.runState.isActive else { fail(stopped("Máy ảo đã dừng khi đang cài Debian.")); return }
            guard Date().timeIntervalSince(installStart) < 6 * 3600 else { fail("Cài đặt chưa xong sau 6 giờ (xem console)."); return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        phase = .rebooting
        step = "Đã cài xong, đang khởi động Xfce từ ổ đĩa…"
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        guard !Task.isCancelled else { return }
        guard await vms.rebootFromDisk() else {
            if !Task.isCancelled { fail("Đã cài xong nhưng không khởi động lại được từ ổ đĩa: bấm nút nguồn › Khởi động lại.") }
            return
        }
        stopListening()
        step = "Xong: Debian Xfce tự đăng nhập (người dùng \(GuestScripts.desktopUser), không mật khẩu); dự án ở ~/Cityiscoding."
        phase = .done
        AppDiagnosticLog.shared.record("setup", "desktop Debian installed in \(Int(Date().timeIntervalSince(installStart) / 60)) min")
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
        let deadline = Date().addingTimeInterval(15 * 60)
        var connected = false
        while !Task.isCancelled && Date() < deadline {
            if let error = vms.startupFailure { fail(error); return }
            if await VMGuestSSH.shared.connect(timeout: 5) != nil { connected = true; break }
            if !vms.runState.isActive { break }
        }
        if let error = vms.startupFailure { fail(error); return }
        guard connected else {
            fail("Máy ảo đã boot từ ổ đĩa nhưng chưa SSH được: \(VMGuestSSH.shared.status)")
            return
        }
        guard !Task.isCancelled else { return }
        let ready = await AlpineRuntimeService.shared.prepare()
        guard !Task.isCancelled else { return }
        guard ready else {
            // prepare() now only fails when the machine is really unreachable; say what it reported.
            if case .failed(let reason) = AlpineRuntimeService.shared.state, !reason.isEmpty {
                fail("Máy ảo đã boot nhưng chưa dùng được: \(reason)")
            } else {
                fail("Máy ảo đã boot nhưng mất kết nối SSH: \(VMGuestSSH.shared.status)")
            }
            return
        }
        stopListening()
        phase = .done
        step = hooksNote.isEmpty ? "Máy ảo sẵn sàng." : "Máy ảo sẵn sàng (có cảnh báo, xem bên dưới)."
    }

    // MARK: - Guest scripts

    /// The Alpine install script lives in `GuestScripts.alpineInstall`, where CI generates and runs it too.
    nonisolated static func installScript(for distro: LinuxDistro, publicKey: String) -> String {
        distro.kind == .helperInstaller
            ? GuestScripts.helperInstall(distroID: distro.id, publicKey: publicKey)
            : GuestScripts.alpineInstall(publicKey: publicKey)
    }

    /// Hooks refreshed over SSH after every boot (idempotent, see `GuestScripts.hooks`): shares mounted, starting
    /// folder for terminal tabs, package-command shims, swap and npm settings.
    ///
    /// Never fatal: a hooks problem becomes `hooksNote` (and `.VMs/hooks-last.log`) while the machine is still marked
    /// ready, so the terminal opens. Returns false only when the VM stopped, was replaced, or the task was cancelled.
    @discardableResult
    public static func refreshGuestHooks() async -> Bool {
        let vms = VirtualMachineService.shared
        let id = vms.runningID
        let name = vms.primary?.name ?? "Alpine"
        guard !Task.isCancelled, vms.runState.isActive else { return false }
        let outcome = await runHooksDetached(GuestScripts.hooks(vmName: name))
        guard !Task.isCancelled, vms.runningID == id, vms.runState.isActive else { return false }
        shared.hooksNote = outcome.ok ? "" : outcome.note
        saveHooksLog(outcome)
        // The share check is advisory too: a 9p problem shows a warning (shareStatus) instead of blocking.
        await vms.checkShares(retry: false)
        guard !Task.isCancelled, vms.runningID == id, vms.runState.isActive else { return false }
        vms.markGuestHooksReady()
        return true
    }

    /// What the last hooks run reported when it did not end cleanly (empty when it did).
    @Published public private(set) var hooksNote = ""

    struct HooksOutcome {
        var code: Int32?
        var log: String
        var ok: Bool
        var note: String
    }

    /// The hooks run detached in the guest (`nohup`, log file, exit-code file) and are polled here. A slow first boot
    /// on an emulated CPU used to hit the SSH command's time limit (code -1), which failed the whole setup; a dropped
    /// connection no longer matters, and a run still going is joined instead of started a second time.
    private static func runHooksDetached(_ script: String) async -> HooksOutcome {
        let ssh = VMGuestSSH.shared
        let dir = "/var/lib/3012/hooks"
        let encoded = Data(script.utf8).base64EncodedString()
        // Not named `launch`: Tools/ci/guest_boot_test.py reads DietPi's `let launch = ` from this file.
        let hooksLaunch = """
        D=\(dir); mkdir -p "$D" || { echo hooks-nodir; exit 1; }
        P=$(cat "$D/pid" 2>/dev/null)
        if [ -n "$P" ] && kill -0 "$P" 2>/dev/null && grep -qa cityiscoding-hooks "/proc/$P/cmdline" 2>/dev/null; then
          echo hooks-joined
        else
          printf %s '\(encoded)' | base64 -d > "$D/hooks.sh" || { echo hooks-write-failed; exit 1; }
          rm -f "$D/done"; : > "$D/log"
          nohup sh -c 'sh \(dir)/hooks.sh > \(dir)/log 2>&1; echo $? > \(dir)/done' cityiscoding-hooks </dev/null >/dev/null 2>&1 &
          echo $! > "$D/pid"
          echo hooks-started
        fi
        """
        var started = await ssh.run(hooksLaunch, timeout: 90)
        if started.code == -1, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            started = await ssh.run(hooksLaunch, timeout: 120)
        }
        guard started.output.contains("hooks-started") || started.output.contains("hooks-joined") else {
            let detail = started.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)
            return HooksOutcome(code: nil, log: String(detail), ok: false,
                                note: "Không khởi chạy được hooks trong máy ảo (mã \(started.code)): \(detail)")
        }
        let poll = """
        D=\(dir); printf '__DONE:%s\\n' "$(cat "$D/done" 2>/dev/null)"
        P=$(cat "$D/pid" 2>/dev/null); if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then echo __ALIVE; fi
        echo __LOG; tail -c 64000 "$D/log" 2>/dev/null
        """
        // An emulated first boot without JIT can need many minutes (swap file, npm settings, first apt/apk calls).
        let limit: TimeInterval = VirtualMachineService.shared.runningWithoutJIT ? 40 * 60 : 20 * 60
        let deadline = Date().addingTimeInterval(limit)
        var lastLog = ""
        while Date() < deadline {
            if Task.isCancelled || !VirtualMachineService.shared.runState.isActive {
                return HooksOutcome(code: nil, log: lastLog, ok: false, note: "Máy ảo đã dừng khi đang chạy hooks.")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let result = await ssh.run(poll, timeout: 45)
            // A hiccup of the connection: the hooks keep running in the guest, just look again.
            guard result.code != -1, let logRange = result.output.range(of: "__LOG") else { continue }
            lastLog = String(result.output[logRange.upperBound...]).trimmingCharacters(in: .newlines)
            let doneValue = result.output.components(separatedBy: "\n")
                .first { $0.hasPrefix("__DONE:") }
                .map { String($0.dropFirst("__DONE:".count)).trimmingCharacters(in: .whitespaces) } ?? ""
            if let code = Int32(doneValue) {
                let ok = code == 0 && lastLog.contains("hooks-ok")
                return HooksOutcome(code: code, log: lastLog, ok: ok, note: ok ? "" : hooksNoteText(code: code, log: lastLog))
            }
            if !result.output.contains("__ALIVE") {
                // Killed (out of memory, reboot) without writing its exit code.
                return HooksOutcome(code: nil, log: lastLog, ok: false, note: hooksNoteText(code: nil, log: lastLog))
            }
        }
        return HooksOutcome(code: nil, log: lastLog, ok: false,
                            note: "Hooks vẫn đang chạy nền sau \(Int(limit / 60)) phút; terminal vẫn dùng được. Chi tiết: .VMs/hooks-last.log")
    }

    private static func hooksNoteText(code: Int32?, log: String) -> String {
        let tail = log.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(3).joined(separator: " · ")
        let codeText = code.map { "mã \($0)" } ?? "không có mã thoát"
        return "Hooks của máy ảo kết thúc bất thường (\(codeText))\(tail.isEmpty ? "" : ": " + String(tail.prefix(300))). Terminal vẫn dùng được; chi tiết: .VMs/hooks-last.log"
    }

    /// Evidence for the next report: the whole outcome lands next to qemu-last.log.
    private static func saveHooksLog(_ outcome: HooksOutcome) {
        let url = VirtualMachineService.shared.rootDirectory.appendingPathComponent("hooks-last.log")
        let header = "date: \(ISO8601DateFormatter().string(from: Date()))\ncode: \(outcome.code.map(String.init) ?? "none")\nok: \(outcome.ok)\nnote: \(outcome.note)\n---\n"
        try? (header + outcome.log + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
