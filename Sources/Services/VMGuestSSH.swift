import Foundation
import Citadel
import NIOCore
import NIOSSH
import Crypto

/// Something that can run a shell script and return its output; implemented by the user's own SSH server
/// (`SSHWorkspaceService`) and by the terminal VM (`VMGuestSSH`). The Claude Code integration runs on either.
@MainActor
public protocol ClaudeShellHost: AnyObject {
    var isConnected: Bool { get }
    func executeCommandOnVPS(_ command: String) async -> String
    /// Like `executeCommandOnVPS`, but gives up after `timeout` seconds: for status polls, which must never hold a
    /// screen still while one SSH request is stuck.
    func executeCommand(_ command: String, timeout: TimeInterval) async -> String
}

extension ClaudeShellHost {
    public func executeCommand(_ command: String, timeout: TimeInterval) async -> String {
        await executeCommandOnVPS(command)
    }
}

extension SSHWorkspaceService: ClaudeShellHost {}

/// Lets `AlpineProcess` drive a process that is not an iSH session (a process inside the VM, over SSH).
/// Called on the main thread.
public protocol AlpineProcessBackend: AnyObject {
    func write(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    func signal(_ sig: Int32)
    func hangup()
}

/// SSH into the terminal VM (QEMU forwards 127.0.0.1:<sshPort> to the guest's port 22). The first-run setup puts
/// this device's key (`KeychainVault`, id "vm-ed25519") into the guest's /root/.ssh/authorized_keys.
@MainActor
public final class VMGuestSSH: ObservableObject, ClaudeShellHost {
    public static let shared = VMGuestSSH()
    public static let keyID = "vm-ed25519"

    @Published public private(set) var connected = false
    @Published public private(set) var status = ""

    private var client: SSHClient?
    private var connecting: Task<SSHClient?, Never>?
    private var connectGeneration = 0
    private var connectDeadline = Date.distantPast

    private init() {}

    public var isConnected: Bool { connected && client?.isConnected == true }

    /// `ssh-ed25519 …` line that the installer writes into the guest.
    public var publicKeyLine: String {
        KeychainVault.generateOrLoadDeviceEd25519Key(keyID: Self.keyID).publicKeyAuthorizedLine
    }

    func vmStopped() {
        connectGeneration &+= 1
        let old = client
        client = nil
        connected = false
        connecting?.cancel()
        connecting = nil
        Task { try? await old?.close() }
    }

    /// Connects (or reuses the connection). `timeout` covers the guest still booting: sshd answers only at the end.
    @discardableResult
    public func connect(timeout: TimeInterval = 20) async -> SSHClient? {
        guard !Task.isCancelled else { return nil }
        if let client, client.isConnected { return client }
        connectDeadline = max(connectDeadline, Date().addingTimeInterval(timeout))
        if let task = connecting {
            let result = await task.value
            return Task.isCancelled ? nil : result
        }
        guard let vm = VirtualMachineService.shared.primary else {
            status = "Chưa có máy ảo terminal."
            return nil
        }
        let port = vm.sshPort
        let generation = connectGeneration
        let task = Task { @MainActor () -> SSHClient? in
            defer { if self.connectGeneration == generation { self.connecting = nil; self.connectDeadline = .distantPast } }
            let keyPair = KeychainVault.generateOrLoadDeviceEd25519Key(keyID: Self.keyID)
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyPair.rawPrivateKey) else {
                self.status = "Không đọc được khoá SSH của máy ảo."
                return nil
            }
            var lastError = ""
            repeat {
                if Task.isCancelled || self.connectGeneration != generation { return nil }
                if let failure = VirtualMachineService.shared.startupFailure {
                    self.status = failure
                    return nil
                }
                guard VirtualMachineService.shared.runState.isActive else {
                    self.status = "Máy ảo chưa chạy."
                    return nil
                }
                do {
                    let client = try await SSHClient.connect(
                        host: "127.0.0.1",
                        port: port,
                        authenticationMethod: .ed25519(username: "root", privateKey: key),
                        hostKeyValidator: .acceptAnything(),
                        reconnect: .never,
                        connectTimeout: .seconds(45)
                    )
                    guard !Task.isCancelled, self.connectGeneration == generation, VirtualMachineService.shared.runState.isActive else {
                        try? await client.close()
                        return nil
                    }
                    client.onDisconnect { [weak self] in
                        Task { @MainActor in
                            guard let self, self.client === client else { return }
                            self.client = nil
                            self.connected = false
                        }
                    }
                    self.client = client
                    self.connected = true
                    self.status = "Đã kết nối máy ảo"
                    return client
                } catch {
                    lastError = error.localizedDescription
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            } while Date() < self.connectDeadline
            self.status = "Không SSH được vào máy ảo: \(lastError)"
            return nil
        }
        connecting = task
        let result = await task.value
        return Task.isCancelled ? nil : result
    }

    /// Commands over a disk image's published default login, for an image without cloud-init (DietPi), all on one
    /// connection. Its SSH server (Dropbear) has no AES-GCM, so the wider algorithm set is offered, and it takes at
    /// most 9000 bytes per command. Returns the last command's output, nil when any step cannot be done.
    func runWithPassword(_ scripts: [String], user: String, password: String, port: Int) async -> String? {
        let work = Task { () -> String? in
            let client: SSHClient
            do {
                client = try await SSHClient.connect(
                host: "127.0.0.1",
                port: port,
                authenticationMethod: .passwordBased(username: user, password: password),
                hostKeyValidator: .acceptAnything(),
                reconnect: .never,
                algorithms: .all,
                connectTimeout: .seconds(15)
                )
            } catch {
                let detail = error.localizedDescription.lowercased()
                if detail.contains("auth") || detail.contains("permission") {
                    self.status = "SSH từ chối mật khẩu: kiểm tra thông tin đăng nhập hoặc trạng thái first boot."
                } else if detail.contains("timed out") || detail.contains("timeout") {
                    self.status = "SSH hết thời gian chờ: máy ảo có thể đang boot hoặc mạng chưa sẵn sàng."
                } else {
                    self.status = "Không kết nối được SSH bằng mật khẩu: kiểm tra cổng SSH và trạng thái máy ảo."
                }
                return nil
            }
            var output: String?
            for script in scripts {
                guard let buffer = try? await client.executeCommand("(\n\(script)\n) </dev/null 2>&1; true",
                                                                    maxResponseSize: 256 * 1024, mergeStreams: true,
                                                                    inShell: false) else {
                    self.status = "SSH đã kết nối nhưng lệnh cấu hình thất bại hoặc mất kết nối."
                    output = nil
                    break
                }
                output = String(buffer: buffer)
            }
            try? await client.close()
            return output
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: 150_000_000_000)
            work.cancel()
        }
        let result = await work.value
        timer.cancel()
        return result
    }

    nonisolated static func quote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Processes

    /// Interactive login shell on a PTY (terminal tabs). The starting folder travels as A3012_CWD, which
    /// /etc/profile.d/3012.sh in the guest honours (sshd accepts it: `AcceptEnv A3012_*`).
    public func startShell(cwd: String, cols: Int, rows: Int, persistentName: String? = nil) -> AlpineProcess {
        let process = AlpineProcess()
        let backend = VMProcessBackend(process: process, interactive: true)
        process.backend = backend
        AlpineRuntimeService.shared.processStarted()
        backend.task = Task { [weak self] in
            guard let client = await self?.connect(timeout: 60) else {
                backend.fail("\r\n[Không kết nối được máy ảo: \(self?.status ?? "")]\r\n")
                return
            }
            // Wait for the share mounts of this boot: a shell started before them works in the disk folder hidden
            // under /workspace or /root, so its files never reach the iPhone.
            let hooksReady = await MainActor.run { VirtualMachineService.shared.guestHooksReady }
            if !hooksReady {
                await backend.deliver(Array("\u{1B}[2m[Cityiscoding] Đang gắn thư mục chia sẻ iPhone ↔ Linux…\u{1B}[0m\r\n".utf8))
                for _ in 0..<240 {
                    if Task.isCancelled || !VirtualMachineService.shared.runState.isActive { break }
                    if case .failed = AlpineRuntimeService.shared.state { break }
                    if VirtualMachineService.shared.guestHooksReady { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            guard !Task.isCancelled, VirtualMachineService.shared.runState.isActive else {
                backend.fail("\r\n[Máy ảo đã dừng.]\r\n")
                return
            }
            // Shares not confirmed yet: still open the shell (it works on the VM disk) and say so, instead of failing.
            if !VirtualMachineService.shared.guestHooksReady {
                await backend.deliver(Array("\u{1B}[2m[Cityiscoding] Thư mục chia sẻ chưa sẵn sàng; file tạo lúc này nằm trên ổ đĩa máy ảo.\u{1B}[0m\r\n".utf8))
            }
            let note = VMGuestSetup.shared.hooksNote
            if !note.isEmpty {
                await backend.deliver(Array("\u{1B}[33m[Cityiscoding] \(note)\u{1B}[0m\r\n".utf8))
            }
            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true, term: "xterm-256color",
                terminalCharacterWidth: max(cols, 20), terminalRowHeight: max(rows, 5),
                terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:]))
            var env = [SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "A3012_CWD", value: cwd),
                       SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "LANG", value: "C.UTF-8")]
            if let persistentName, !persistentName.isEmpty {
                env.append(SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: "A3012_TMUX", value: persistentName))
            }
            do {
                try await client.withPTY(request, environment: env) { inbound, outbound in
                    await backend.attach(outbound)
                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(let buffer), .stderr(let buffer):
                            await backend.deliver(Array(buffer.readableBytesView))
                        }
                    }
                }
                backend.finish(code: 0)
            } catch let failed as SSHClient.CommandFailed {
                backend.finish(code: Int32(failed.exitCode))
            } catch {
                backend.finish(code: 255)
            }
        }
        return process
    }

    /// Non-interactive process (extension host, agent commands): SSH exec channel, stdout and stderr merged.
    /// Its PID is recorded so `signal` can reach the whole process group.
    public func startProcess(program: String, arguments: [String], environment: [String: String], cwd: String) -> AlpineProcess {
        let process = AlpineProcess()
        let backend = VMProcessBackend(process: process, interactive: false)
        process.backend = backend
        AlpineRuntimeService.shared.processStarted()
        let token = UUID().uuidString.prefix(12).lowercased()
        backend.pidFile = "/tmp/.3012-proc/\(token)"
        var env = AlpineRuntimeService.defaultEnvironment
        // Same cache and puppeteer settings as terminal tabs (/etc/profile.d/3012.sh), so agent commands behave alike.
        env["npm_config_cache"] = "/var/cache/npm"
        env["PIP_CACHE_DIR"] = "/var/cache/pip"
        env["XDG_CACHE_HOME"] = "/var/cache/xdg"
        env["PUPPETEER_SKIP_DOWNLOAD"] = "1"
        for (k, v) in environment { env[k] = v }
        let envPart = env.sorted { $0.key < $1.key }.map { "\($0.key)=\(Self.quote($0.value))" }.joined(separator: " ")
        let command = ([program] + arguments).map(Self.quote).joined(separator: " ")
        let script = "mkdir -p /tmp/.3012-proc; echo $$ > \(backend.pidFile); cd \(Self.quote(cwd)) 2>/dev/null || cd /; exec env \(envPart) \(command) 2>&1"
        backend.task = Task { [weak self] in
            guard let client = await self?.connect(timeout: 60) else {
                backend.fail("[Không kết nối được máy ảo: \(self?.status ?? "")]\n")
                return
            }
            do {
                try await client.withExec(script) { inbound, outbound in
                    await backend.attach(outbound)
                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(let buffer), .stderr(let buffer):
                            await backend.deliver(Array(buffer.readableBytesView))
                        }
                    }
                }
                backend.finish(code: 0)
            } catch let failed as SSHClient.CommandFailed {
                backend.finish(code: Int32(failed.exitCode))
            } catch {
                backend.finish(code: 255)
            }
        }
        return process
    }

    /// Ends a long run whose exit never arrived (the SSH channel was lost while iOS had the app suspended), so the
    /// agent does not wait forever. Cancel the task when the process exits normally.
    public func watchLiveness(_ process: AlpineProcess) -> Task<Void, Never> {
        Task { [weak self, weak process] in
            var gone = 0
            var unreachable = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self, let backend = process?.backend as? VMProcessBackend else { return }
                let file = Self.quote(backend.pidFile)
                let result = await self.run("[ -s \(file) ] && kill -0 $(cat \(file)) 2>/dev/null && echo ALIVE || echo GONE", timeout: 15)
                if result.output.contains("ALIVE") {
                    gone = 0
                    unreachable = 0
                } else if result.output.contains("GONE") {
                    gone += 1
                } else {
                    unreachable += 1
                }
                // Twice gone, or no way to ask for several minutes.
                if gone >= 2 || unreachable >= 12 {
                    backend.fail("\n[Mất kết nối với tiến trình trong máy ảo.]\n")
                    return
                }
            }
        }
    }

    /// Runs `kill -<sig> -- -<pgid>` for a process started by `startProcess`.
    func kill(pidFile: String, signal sig: Int32) {
        let script = "P=$(cat \(pidFile) 2>/dev/null); [ -n \"$P\" ] && { kill -\(sig) -- -$P 2>/dev/null || kill -\(sig) $P 2>/dev/null; }; true"
        Task { _ = await self.run(script, timeout: 15) }
    }

    // MARK: - One-shot commands

    /// Output (stdout+stderr) and exit code of `script` run by /bin/sh in the guest.
    public func run(_ script: String, timeout: TimeInterval, maxBytes: Int = 4 * 1024 * 1024) async -> (code: Int32, output: String) {
        var attempt = 1
        while true {
            let result = await runOnce(script, timeout: timeout, maxBytes: maxBytes)
            // A refused channel means the command never started (terminals, watchers and agents share one
            // connection and sshd limits its sessions), so asking again is safe. Other failures are not repeated:
            // the command may already have run.
            guard result.refused, attempt < 5, !Task.isCancelled else { return (result.code, result.output) }
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 800_000_000)
            attempt += 1
        }
    }

    private func runOnce(_ script: String, timeout: TimeInterval, maxBytes: Int) async -> (code: Int32, output: String, refused: Bool) {
        guard !Task.isCancelled, let client = await connect(timeout: 30), !Task.isCancelled else { return (-1, status, false) }
        let marker = "__3012_EXIT:"
        // Nothing can type into this channel: a command that asks a question must get end-of-file, not wait forever.
        let wrapped = "(\n\(script)\n) </dev/null 2>&1; printf '\\n\(marker)%d__' $?"
        let work = Task { () -> (Int32, String, Bool) in
            do {
                let buffer = try await client.executeCommand(wrapped, maxResponseSize: maxBytes, mergeStreams: true, inShell: false)
                let raw = String(buffer: buffer)
                guard let range = raw.range(of: marker, options: .backwards) else { return (-1, raw, false) }
                let body = String(raw[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
                let code = Int32(raw[range.upperBound...].prefix { $0.isNumber || $0 == "-" }) ?? -1
                return (code, body, false)
            } catch let failed as SSHClient.CommandFailed {
                return (Int32(failed.exitCode), "", false)
            } catch {
                // `localizedDescription` of an NIOSSHError is only "error 1": its description names the cause.
                let detail = String(describing: error)
                return (-1, "[SSH] \(detail.prefix(240))", detail.contains("channelSetupRejected"))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            work.cancel()
        }
        let result = await work.value
        timer.cancel()
        return result
    }

    /// `ClaudeShellHost`: same contract as `SSHWorkspaceService.executeCommandOnVPS`.
    public func executeCommandOnVPS(_ command: String) async -> String {
        await executeCommand(command, timeout: 600)
    }

    public func executeCommand(_ command: String, timeout: TimeInterval) async -> String {
        let result = await run(command, timeout: timeout)
        if result.code == 0 { return result.output }
        if result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "[Process exited with code \(result.code)]"
        }
        return "\(result.output)\n[Process exited with code \(result.code)]"
    }

    /// Streams the output of `command` like `AlpineRuntimeService.exec` (used for every exec once the VM is the runtime).
    func exec(_ command: String, cwd: String, timeout: TimeInterval, maxBytes: Int,
              onOutput: (([UInt8]) -> Void)?) async -> AlpineExecResult {
        await withCheckedContinuation { (cont: CheckedContinuation<AlpineExecResult, Never>) in
            // Same here: a menu or "[y/N]" would otherwise hang until the timeout.
            let p = startProcess(program: "/bin/sh", arguments: ["-c", "exec </dev/null\n" + command],
                                 environment: ["TERM": "dumb", "NO_COLOR": "1", "CI": "1"], cwd: cwd)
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
            let hardStop = DispatchWorkItem { [weak p] in
                p?.hangup()
                finish(124)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout + 8, execute: hardStop)
            p.onExit = { status in
                timer.cancel()
                hardStop.cancel()
                finish(status >> 8)
            }
        }
    }
}

/// One process in the VM behind an `AlpineProcess`. Used on the main thread only.
final class VMProcessBackend: AlpineProcessBackend {
    weak var process: AlpineProcess?
    let interactive: Bool
    var task: Task<Void, Never>?
    var pidFile = ""
    private var writer: TTYStdinWriter?
    private var pendingInput: [[UInt8]] = []
    private var pendingSize: (Int, Int)?
    private var done = false
    // Keeps the process object alive while the channel runs (iSH sessions do the same with passRetained).
    private var keepAlive: AlpineProcess?

    init(process: AlpineProcess, interactive: Bool) {
        self.process = process
        self.interactive = interactive
        self.keepAlive = process
    }

    func attach(_ writer: TTYStdinWriter) {
        self.writer = writer
        let queued = pendingInput
        pendingInput.removeAll()
        for bytes in queued { send(bytes) }
        if let (cols, rows) = pendingSize { resize(cols: cols, rows: rows) }
    }

    func deliver(_ bytes: [UInt8]) {
        process?.receiveExternal(bytes)
    }

    func fail(_ message: String) {
        deliver(Array(message.utf8))
        finish(code: 255)
    }

    func finish(code: Int32) {
        guard !done else { return }
        done = true
        writer = nil
        process?.finishExternal(status: code << 8)
        keepAlive = nil
    }

    private func send(_ bytes: [UInt8]) {
        guard let writer else {
            pendingInput.append(bytes)
            return
        }
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        let out = buffer
        Task { try? await writer.write(out) }
    }

    func write(_ bytes: [UInt8]) {
        guard !done else { return }
        send(bytes)
    }

    func resize(cols: Int, rows: Int) {
        guard interactive, !done else { return }
        guard let writer else {
            pendingSize = (cols, rows)
            return
        }
        Task { try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0) }
    }

    func signal(_ sig: Int32) {
        guard !done else { return }
        if interactive {
            if sig == 2 { send([0x03]); return }
            hangup()
            return
        }
        let file = pidFile
        Task { @MainActor in VMGuestSSH.shared.kill(pidFile: file, signal: sig) }
        if sig == 9 {
            // The channel closes once the process is gone; make sure it does even if kill raced the start.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.hangup() }
        }
    }

    func hangup() {
        guard !done else { return }
        if !interactive {
            let file = pidFile
            Task { @MainActor in VMGuestSSH.shared.kill(pidFile: file, signal: 1) }
        }
        task?.cancel()
        finish(code: 129)
    }
}
