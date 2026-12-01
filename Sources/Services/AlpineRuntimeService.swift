import Foundation
import ZIPFoundation

/// Result of a non-interactive command run inside Alpine (used by the coding agent and the code runner).
public struct AlpineExecResult {
    public let exitCode: Int32
    public let output: String
    public let timedOut: Bool
    public let truncated: Bool
}

/// A process running in the emulated Alpine kernel on its own pseudo-terminal.
/// All callbacks are delivered on the main thread.
public final class AlpineProcess {
    public internal(set) var handle: Int32 = 0
    /// Set for processes that run in the terminal VM (over SSH) instead of the iSH emulator.
    var backend: AlpineProcessBackend?
    public var onOutput: (([UInt8]) -> Void)? {
        didSet { flushPending() }
    }
    public var onExit: ((Int32) -> Void)?
    public private(set) var isRunning = true
    private var pending: [UInt8] = []
    private var finished = false
    private let ioQueue = DispatchQueue(label: "3012.alpine.io")

    init() {}

    // Called from emulator threads.
    func scheduleDrain() {
        DispatchQueue.main.async { [self] in drain() }
    }

    func handleExit(status: Int32) {
        DispatchQueue.main.async { [self] in
            guard !finished else { return }
            finished = true
            drain()
            isRunning = false
            a3012_session_release(handle)
            onExit?(status)
            Task { @MainActor in AlpineRuntimeService.shared.processEnded() }
            Unmanaged.passUnretained(self).release() // balances passRetained in startProcess
        }
    }

    /// Output from a VM process (main thread).
    func receiveExternal(_ bytes: [UInt8]) {
        guard isRunning else { return }
        deliver(bytes)
    }

    /// End of a VM process (main thread); `status` uses the wait() encoding (exit code << 8).
    func finishExternal(status: Int32) {
        guard !finished else { return }
        finished = true
        isRunning = false
        onExit?(status)
        backend = nil
        Task { @MainActor in AlpineRuntimeService.shared.processEnded() }
    }

    private func drain() {
        guard backend == nil, isRunning, handle > 0 else { return }
        let capacity = 16 * 1024
        var buf = [UInt8](repeating: 0, count: capacity)
        while true {
            let n = a3012_session_read(handle, &buf, capacity)
            if n == 0 { break }
            deliver(Array(buf[0..<n]))
        }
    }

    private func deliver(_ bytes: [UInt8]) {
        if let onOutput {
            onOutput(bytes)
        } else {
            pending.append(contentsOf: bytes)
        }
    }

    private func flushPending() {
        guard onOutput != nil, !pending.isEmpty else { return }
        let bytes = pending
        pending.removeAll()
        onOutput?(bytes)
    }

    public func write(_ bytes: [UInt8]) {
        guard isRunning else { return }
        if let backend { backend.write(bytes); return }
        let h = handle
        ioQueue.async { a3012_session_write(h, bytes, bytes.count) }
    }

    public func resize(cols: Int, rows: Int) {
        guard isRunning else { return }
        if let backend { backend.resize(cols: cols, rows: rows); return }
        let h = handle
        ioQueue.async { a3012_session_resize(h, Int32(cols), Int32(rows)) }
    }

    /// Signals the whole process group (9 = SIGKILL, 2 = SIGINT, 15 = SIGTERM).
    public func signal(_ sig: Int32) {
        guard isRunning else { return }
        if let backend { backend.signal(sig); return }
        let h = handle
        ioQueue.async { a3012_session_signal(h, sig) }
    }

    public func hangup() {
        guard isRunning else { return }
        if let backend { backend.hangup(); return }
        let h = handle
        ioQueue.async { a3012_session_hangup(h) }
    }
}

@MainActor
public final class AlpineRuntimeService: ObservableObject {
    public static let shared = AlpineRuntimeService()

    public enum State: Equatable {
        case notInstalled
        case installing
        case stopped
        case booting
        case ready
        case failed(String)
    }

    @Published public private(set) var state: State = .notInstalled
    @Published public private(set) var lastFatalMessage: String?

    private var prepareTask: Task<Bool, Never>?

    /// Where the root filesystem lives (see `AlpineStorage`: app container, Documents or a folder shared through Files).
    public var rootDirectory: URL { AlpineStorage.shared.rootDirectory }

    /// The kernel keeps files open once booted, so the storage location can only change before the first boot.
    public var canChangeStorage: Bool {
        switch state {
        case .ready, .booting, .installing: return false
        default: return activeProcessCount == 0
        }
    }

    /// Called by `AlpineStorage` after the rootfs moved.
    func storageDidChange() {
        state = FileManager.default.fileExists(atPath: rootDirectory.appendingPathComponent("data").path) ? .stopped : .notInstalled
    }

    /// Number of live processes (interactive shells included); used to decide whether to keep the app alive in background.
    @Published public private(set) var activeProcessCount = 0

    func processStarted() { activeProcessCount += 1 }
    func processEnded() { activeProcessCount = max(0, activeProcessCount - 1) }

    // MARK: - Environment summary (what the coding agent may rely on)

    /// Installed packages and tool versions, refreshed after boot and after package-changing commands.
    @Published public private(set) var environmentSummary: String = UserDefaults.standard.string(forKey: "3012.alpine.envSummary") ?? ""
    private var environmentRefreshedAt: Date?
    private var isRefreshingEnvironment = false

    /// Cheap probe (reads the apk database and the Python site-packages folder, runs no interpreters).
    public func refreshEnvironmentSummary(force: Bool = false) async {
        guard state == .ready, !isRefreshingEnvironment else { return }
        if !force, let at = environmentRefreshedAt, Date().timeIntervalSince(at) < 600 { return }
        isRefreshingEnvironment = true
        defer { isRefreshingEnvironment = false }
        let script = """
        echo "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}") $(uname -m) kernel $(uname -r) cpus $(nproc 2>/dev/null) mem $(awk '/MemTotal/{print int($2/1024)"MB"}' /proc/meminfo 2>/dev/null) package manager $([ -f /etc/alpine-release ] && echo apk || echo apt)"; \
        printf 'tools: '; for t in node npm python3 pip3 git gcc g++ make cmake go rustc cargo java php ruby perl lua5.4 sqlite3 curl wget tmux claude; do command -v $t >/dev/null 2>&1 && printf '%s ' "$t"; done; echo; \
        echo "versions: node $(node -v 2>/dev/null) python $(python3 -V 2>/dev/null | cut -d' ' -f2) git $(git --version 2>/dev/null | cut -d' ' -f3)"; \
        printf 'shared folders (iPhone files): '; grep ' 9p ' /proc/mounts 2>/dev/null | awk '{print $2}' | tr '\\n' ' '; echo; \
        echo "network: $(wget -q -T 4 -O /dev/null http://dl-cdn.alpinelinux.org/alpine/ 2>/dev/null && echo online || echo offline)"; \
        echo "packages:"; if [ -f /etc/alpine-release ]; then apk info -v 2>/dev/null; else apt-mark showmanual 2>/dev/null; fi | sort | head -300 | tr '\\n' ' '; echo; \
        echo "python site-packages:"; ls /usr/lib/python3*/site-packages /usr/lib/python3/dist-packages 2>/dev/null | grep -v -e dist-info -e egg-info -e __pycache__ -e ':' | head -120 | tr '\\n' ' '; echo; \
        echo "global npm modules:"; ls /usr/lib/node_modules /usr/local/lib/node_modules 2>/dev/null | grep -v ':' | head -40 | tr '\\n' ' '; echo
        """
        let result = await exec(script, cwd: "/", timeout: 40, maxBytes: 24 * 1024)
        guard result.exitCode == 0 else { return }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        environmentSummary = String(text.prefix(6000))
        environmentRefreshedAt = Date()
        UserDefaults.standard.set(environmentSummary, forKey: "3012.alpine.envSummary")
    }

    private var tmpDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("alpine", isDirectory: true)
    }

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    public var isBundledRootfsAvailable: Bool {
        Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") != nil
    }

    /// True once the rootfs has been unpacked on this device (no first-run install needed).
    public var isInstalled: Bool {
        FileManager.default.fileExists(atPath: rootDirectory.appendingPathComponent("data").path)
    }

    /// True when Alpine can be used: the terminal VM is installed, or (builds without the QEMU engine) the iSH rootfs.
    public var isAvailable: Bool {
        if usesVM { return VirtualMachineService.shared.primaryInstalled }
        return isBundledRootfsAvailable || FileManager.default.fileExists(atPath: rootDirectory.appendingPathComponent("data").path)
    }

    /// The terminal runs in the QEMU virtual machine (installed from an ISO onto a disk image) whenever this build
    /// embeds the engine. The iSH emulator is then never booted: it is only the fallback for builds without QEMU.
    /// (iSH turns every Linux signal and timer into a host SIGUSR1; with StikDebug attached for JIT each of them
    /// stopped the app in the debugger, which is what made the app lag so badly with JIT on.)
    public var usesVM: Bool { VirtualMachineService.shared.engineStatus.isAvailable }

    private var vmPostBootDone = false

    /// Called by `VirtualMachineService` when QEMU has exited.
    func vmDidStop() {
        guard usesVM else { return }
        if state == .ready || state == .booting { state = .stopped }
        vmPostBootDone = false
        AlpineProvisioner.shared.forgetMachine()
        AlpineNodeCompat.shared.forgetMachine()
    }

    private func prepareVM(progress: ((String) -> Void)?) async -> Bool {
        let vms = VirtualMachineService.shared
        guard let vm = vms.primary, vm.installed else {
            let message = "Chưa thiết lập máy ảo terminal. Mở “Thiết lập máy ảo” để cài Linux từ ISO."
            state = .failed(message)
            progress?(message)
            return false
        }
        if state == .ready, vms.isPrimaryRunning, vms.guestHooksReady, VMGuestSSH.shared.isConnected { return true }
        if let other = vms.runningMachine, other.id != vm.id {
            let message = "Máy ảo “\(other.name)” đang chạy. Tắt máy đó (Cài đặt › Máy ảo) để dùng terminal."
            state = .failed(message)
            progress?(message)
            return false
        }
        state = .booting
        // The setup screen (or another caller) may be starting it right now: wait for that instead of racing it.
        while vms.startInFlight {
            guard !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if !vms.runState.isActive {
            progress?("Đang khởi động máy ảo \(vm.name)…")
            do {
                try await vms.start(vm, bootInstaller: false)
            } catch {
                state = .failed(error.localizedDescription)
                progress?(error.localizedDescription)
                return false
            }
        }
        let noJIT = VirtualMachineService.shared.runningWithoutJIT
        progress?(noJIT ? "Đang chờ máy ảo khởi động xong (SSH, chạy không JIT nên lâu hơn)…" : "Đang chờ máy ảo khởi động xong (SSH)…")
        // Debian / Ubuntu start many more services than Alpine and take far longer on an emulated CPU.
        let slowDistro = vm.linuxDistro.family != .alpine
        guard await VMGuestSSH.shared.connect(timeout: noJIT ? (slowDistro ? 2400 : 1200) : (slowDistro ? 900 : 300)) != nil else {
            let message = VMGuestSSH.shared.status
            state = .failed(message)
            progress?(message)
            return false
        }
        guard !Task.isCancelled else { return false }
        if !vms.guestHooksReady {
            progress?("Đang chuẩn bị máy ảo (thư mục chia sẻ, lệnh hỗ trợ)…")
            // Only false when the machine stopped or was replaced: hooks problems are warnings (VMGuestSetup.hooksNote).
            guard await VMGuestSetup.refreshGuestHooks(), !Task.isCancelled else {
                if !Task.isCancelled { state = .failed("Máy ảo đã dừng khi đang chuẩn bị.") }
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        guard vms.isPrimaryRunning else {
            state = .failed("Máy ảo đã dừng.")
            return false
        }
        // sshd is reloaded by the hooks: a channel that dropped meanwhile is opened again rather than failing.
        if !VMGuestSSH.shared.isConnected, await VMGuestSSH.shared.connect(timeout: 90) == nil {
            let message = VMGuestSSH.shared.status
            state = .failed(message)
            progress?(message)
            return false
        }
        guard !Task.isCancelled else { return false }
        state = .ready
        if !vmPostBootDone {
            vmPostBootDone = true
            AlpinePersistenceService.shared.start()
            Task {
                await self.refreshEnvironmentSummary(force: true)
                Task { @MainActor in await AlpineProvisioner.shared.runIfNeeded() }
                await ClaudeCodeSSHService.vm.syncAfterConnect(ssh: VMGuestSSH.shared)
                Task { @MainActor in
                    await CursorCLIService.shared.refreshStatus()
                    await AgentAutoUpdater.shared.run()
                }
            }
        }
        return true
    }

    private init() {
        if FileManager.default.fileExists(atPath: rootDirectory.appendingPathComponent("data").path) {
            state = .stopped
        }
    }

    // MARK: - Install & boot

    /// Installs (first run) and boots the emulated kernel. Safe to call repeatedly.
    public func prepare(progress: ((String) -> Void)? = nil) async -> Bool {
        if state == .ready, !usesVM || (VirtualMachineService.shared.isPrimaryRunning && VirtualMachineService.shared.guestHooksReady && VMGuestSSH.shared.isConnected) { return true }
        if let task = prepareTask { return await task.value }
        let task = Task { @MainActor () -> Bool in
            defer { self.prepareTask = nil }
            if self.usesVM { return await self.prepareVM(progress: progress) }
            do {
                try await self.installIfNeeded(progress: progress)
                try await self.bootIfNeeded(progress: progress)
                return true
            } catch {
                self.state = .failed(error.localizedDescription)
                progress?("Alpine: \(error.localizedDescription)")
                return false
            }
        }
        prepareTask = task
        return await task.value
    }

    private func installIfNeeded(progress: ((String) -> Void)?) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootDirectory.appendingPathComponent("data").path) { return }
        guard let zip = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw NSError(domain: "Alpine", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Bản build này không kèm rootfs Alpine (thiếu alpine-rootfs.zip)."])
        }
        state = .installing
        progress?("Đang cài Alpine Linux (lần đầu)…")
        let target = rootDirectory
        let staging = target.deletingLastPathComponent().appendingPathComponent("alpine.installing", isDirectory: true)
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try fm.unzipItem(at: zip, to: staging)
            try? fm.removeItem(at: target)
            try fm.moveItem(at: staging, to: target)
        }.value
        var url = target
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        state = .stopped
    }

    private func bootIfNeeded(progress: ((String) -> Void)?) async throws {
        if state == .ready { return }
        state = .booting
        progress?("Đang khởi động nhân Alpine…")
        let root = rootDirectory.path
        let tmp = tmpDirectory
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        AlpineStorage.shared.ensureLayout()
        // Shared layout: /workspace is the whole projects folder inside the Alpine folder; legacy: Documents/Workspace.
        let workspace = AlpineStorage.shared.usesSharedLayout
            ? AlpineStorage.shared.projectsDirectory
            : documentsDirectory.appendingPathComponent("Workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let docs = documentsDirectory.path
        let extensionsDir = ExtensionPaths.root
        try? FileManager.default.createDirectory(at: extensionsDir, withIntermediateDirectories: true)
        let extensionsPath = extensionsDir.path
        let err: Int32 = await Task.detached(priority: .userInitiated) {
            let fatal: a3012_fatal_fn = { message in
                let text = message.map { String(cString: $0) } ?? "unknown"
                Task { @MainActor in AlpineRuntimeService.shared.lastFatalMessage = text }
            }
            var rc = a3012_boot(root, tmp.path, fatal)
            if rc >= 0 { rc = a3012_mount_host_dir(workspace.path, "/workspace") }
            if rc >= 0 { rc = a3012_mount_host_dir(docs, "/documents") }
            // VS Code extensions (and their Node host) are visible to Alpine; a failure here must not block boot.
            if rc >= 0 { _ = a3012_mount_host_dir(extensionsPath, ExtensionPaths.guestMount) }
            return rc
        }.value
        guard err >= 0 else {
            throw NSError(domain: "Alpine", code: Int(err), userInfo: [NSLocalizedDescriptionKey:
                "Không khởi động được nhân Alpine (mã lỗi \(err))."])
        }
        state = .ready
        // Flush to disk when iOS is about to suspend / kill the app (UTM-style) and keep the terminal tabs saved.
        AlpinePersistenceService.shared.start()
        Task {
            await AlpineShims.installIfNeeded()
            await self.refreshEnvironmentSummary(force: true)
            // Let the user's own shell start first, then top up the programming toolchain in the background.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await AlpineProvisioner.shared.runIfNeeded()
        }
    }

    // MARK: - Paths

    /// Returns `guest` when that directory still exists, so a restored terminal tab never starts in a deleted folder.
    /// /workspace and /documents are host folders; everything else is a plain folder under `<Alpine folder>/data`.
    func existingGuestDirectory(_ guest: String) -> String? {
        guard guest.hasPrefix("/"), !guest.contains("..") else { return nil }
        let host: String
        if usesVM, guest == "/workspace" || guest.hasPrefix("/workspace/") {
            // Terminal VM: /workspace is only a link to /root now.
            host = VirtualMachineService.shared.linuxHomeDirectory.path + String(guest.dropFirst("/workspace".count))
        } else if guest == "/workspace" || guest.hasPrefix("/workspace/") {
            host = workspaceHostDirectory.path + String(guest.dropFirst("/workspace".count))
        } else if guest == "/documents" || guest.hasPrefix("/documents/") {
            host = documentsDirectory.path + String(guest.dropFirst("/documents".count))
        } else if guest == "/" {
            return guest
        } else if guest.hasPrefix("/proc") || guest.hasPrefix("/dev") {
            return nil
        } else if usesVM, VirtualMachineService.shared.linuxHomesShared, guest == "/root" || guest.hasPrefix("/root/") {
            host = VirtualMachineService.shared.linuxHomeDirectory.path + String(guest.dropFirst("/root".count))
        } else if usesVM, guest == "/home" || guest.hasPrefix("/home/") {
            host = LinuxStorageLayout.systemHome(in: VirtualMachineService.appDocuments).path + String(guest.dropFirst("/home".count))
        } else if usesVM, guest == "/var/www" || guest.hasPrefix("/var/www/") {
            host = LinuxStorageLayout.www(in: VirtualMachineService.appDocuments).path + String(guest.dropFirst("/var/www".count))
        } else if usesVM, guest == "/srv" || guest.hasPrefix("/srv/") {
            host = LinuxStorageLayout.srv(in: VirtualMachineService.appDocuments).path + String(guest.dropFirst("/srv".count))
        } else if usesVM {
            // The guest's own disk is not visible from iOS; the shell falls back to $HOME if the folder is gone.
            return guest
        } else {
            host = rootDirectory.appendingPathComponent("data").path + guest
        }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: host, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? guest : nil
    }

    /// Folder GitHub Clone writes into: the projects folder = Linux's /root (Files › Cityiscoding › root), the same
    /// folder the project list reads, so a clone is opened in place (never copied to _ExternalFolders).
    public var gitCloneParentDirectory: URL {
        let folder = AlpineStorage.shared.projectsDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The iOS folder that holds the projects (iSH: mounted at /workspace).
    /// In the terminal VM this is the projects folder = Linux's /root (Files › Cityiscoding › root).
    public var workspaceHostDirectory: URL {
        usesVM || AlpineStorage.shared.usesSharedLayout
            ? AlpineStorage.shared.projectsDirectory
            : documentsDirectory.appendingPathComponent("Workspace", isDirectory: true)
    }

    /// Maps a host URL inside Documents to the path it has inside Alpine.
    /// Projects are folders of Linux's /root (Files › Cityiscoding › root): `/root/<repo>` in the terminal VM. The iSH
    /// emulator (builds without QEMU) still mounts the projects folder at /workspace.
    public func guestPath(for host: URL?) -> String {
        let fallback = usesVM ? "/root" : "/workspace"
        guard let host else { return fallback }
        let h = host.standardizedFileURL.path
        let docs = documentsDirectory.standardizedFileURL.path
        if usesVM {
            let documents = VirtualMachineService.appDocuments
            for (folder, guest) in [(VirtualMachineService.shared.linuxHomeDirectory, "/root"),
                                    (LinuxStorageLayout.systemHome(in: documents), "/home"),
                                    (LinuxStorageLayout.www(in: documents), "/var/www"),
                                    (LinuxStorageLayout.srv(in: documents), "/srv")] {
                let base = folder.standardizedFileURL.path
                if h == base { return guest }
                if h.hasPrefix(base + "/") { return guest + String(h.dropFirst(base.count)) }
            }
        } else {
            let storage = AlpineStorage.shared
            let ws = (storage.usesSharedLayout
                      ? storage.projectsDirectory
                      : documentsDirectory.appendingPathComponent("Workspace")).standardizedFileURL.path
            if h == ws { return "/workspace" }
            if h.hasPrefix(ws + "/") { return "/workspace" + String(h.dropFirst(ws.count)) }
        }
        if h == docs { return "/documents" }
        if h.hasPrefix(docs + "/") { return "/documents" + String(h.dropFirst(docs.count)) }
        return fallback
    }

    // MARK: - Processes

    public static let defaultEnvironment: [String: String] = [
        "TERM": "xterm-256color",
        "HOME": "/root",
        "USER": "root",
        "LOGNAME": "root",
        "SHELL": "/bin/sh",
        "LANG": "C.UTF-8",
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    ]

    public func startProcess(
        program: String,
        arguments: [String],
        environment: [String: String] = [:],
        cwd: String = "/workspace",
        cols: Int = 80,
        rows: Int = 24
    ) -> AlpineProcess? {
        guard state == .ready else { return nil }
        if usesVM {
            if program == "/bin/sh" && arguments == ["-l"] {
                return VMGuestSSH.shared.startShell(cwd: cwd, cols: cols, rows: rows)
            }
            return VMGuestSSH.shared.startProcess(program: program, arguments: arguments, environment: environment, cwd: cwd)
        }
        var env = Self.defaultEnvironment
        for (k, v) in environment { env[k] = v }
        let argv = [program] + arguments
        let envp = env.map { "\($0.key)=\($0.value)" }

        let process = AlpineProcess()
        // Retained for the lifetime of the session; balanced in AlpineProcess.handleExit.
        let ctx = Unmanaged.passRetained(process).toOpaque()

        let ready: a3012_ready_fn = { ctx in
            guard let ctx else { return }
            Unmanaged<AlpineProcess>.fromOpaque(ctx).takeUnretainedValue().scheduleDrain()
        }
        let done: a3012_done_fn = { ctx, status in
            guard let ctx else { return }
            Unmanaged<AlpineProcess>.fromOpaque(ctx).takeUnretainedValue().handleExit(status: status)
        }

        let id: Int32 = Self.withCStrings(argv) { argvPtr in
            Self.withCStrings(envp) { envPtr in
                a3012_session_start(program, argvPtr, envPtr, cwd, Int32(cols), Int32(rows), ready, done, ctx)
            }
        }
        guard id > 0 else {
            Unmanaged<AlpineProcess>.fromOpaque(ctx).release()
            return nil
        }
        process.handle = id
        processStarted()
        return process
    }

    /// Opens an interactive login shell. In the terminal VM `persistentName` names the tmux session the shell
    /// lives in, so it (and its processes) can be attached again after the connection drops.
    public func startShell(cwd: String = "/workspace", cols: Int = 80, rows: Int = 24, persistentName: String? = nil) -> AlpineProcess? {
        if usesVM, state == .ready {
            return VMGuestSSH.shared.startShell(cwd: cwd, cols: cols, rows: rows, persistentName: persistentName)
        }
        return startProcess(program: "/bin/sh", arguments: ["-l"], cwd: cwd, cols: cols, rows: rows)
    }

    /// Runs `command` with /bin/sh -c and collects the output (stdout+stderr, ANSI-free terminal type).
    public func exec(
        _ command: String,
        cwd: String = "/workspace",
        timeout: TimeInterval = 120,
        maxBytes: Int = 48 * 1024,
        onOutput: (([UInt8]) -> Void)? = nil
    ) async -> AlpineExecResult {
        guard await prepare() else {
            return AlpineExecResult(exitCode: -1, output: "Alpine runtime is not available.", timedOut: false, truncated: false)
        }
        if usesVM {
            return await VMGuestSSH.shared.exec(command, cwd: cwd, timeout: timeout, maxBytes: maxBytes, onOutput: onOutput)
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<AlpineExecResult, Never>) in
            guard let p = startProcess(
                program: "/bin/sh",
                arguments: ["-c", command],
                environment: ["TERM": "dumb", "NO_COLOR": "1", "CI": "1"],
                cwd: cwd,
                cols: 200,
                rows: 50
            ) else {
                cont.resume(returning: AlpineExecResult(exitCode: -1, output: "Could not start process.", timedOut: false, truncated: false))
                return
            }
            var collected: [UInt8] = []
            var truncated = false
            var timedOut = false
            var resumed = false
            p.onOutput = { bytes in
                onOutput?(bytes)
                if collected.count < maxBytes {
                    collected.append(contentsOf: bytes.prefix(maxBytes - collected.count))
                } else {
                    truncated = true
                }
            }
            func finish(_ code: Int32) {
                guard !resumed else { return }
                resumed = true
                let text = String(decoding: collected, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
                cont.resume(returning: AlpineExecResult(exitCode: code, output: text, timedOut: timedOut, truncated: truncated))
            }
            let timer = DispatchWorkItem { [weak p] in
                timedOut = true
                p?.signal(9)
            }
            // Hard stop: if SIGKILL does not end the process (emulator hang), give up after a grace period.
            let hardStop = DispatchWorkItem { [weak p] in
                p?.hangup()
                finish(124)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout + 8, execute: hardStop)
            p.onExit = { status in
                timer.cancel()
                hardStop.cancel()
                finish((status & 0x7f) != 0 ? 128 + (status & 0x7f) : (status >> 8))
            }
        }
    }

    // MARK: - Helpers

    private static func withCStrings<R>(
        _ strings: [String],
        _ body: (UnsafePointer<UnsafePointer<CChar>?>) -> R
    ) -> R {
        var pointers: [UnsafePointer<CChar>?] = strings.map { UnsafePointer<CChar>(strdup($0)) }
        pointers.append(nil)
        defer {
            for p in pointers { if let p { free(UnsafeMutablePointer(mutating: p)) } }
        }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
