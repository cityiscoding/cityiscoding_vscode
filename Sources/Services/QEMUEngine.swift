import Foundation
import Darwin

/// Runs one QEMU system emulator in-process, the way UTM does on iOS (no fork/exec on iOS):
/// `dlopen` the embedded `qemu-<arch>-softmmu.framework`, call `qemu_init(argc, argv, envp)`, then
/// `qemu_main_loop()` and `qemu_cleanup()` on a dedicated thread with a large stack.
///
/// QEMU calls `exit()` on fatal errors and on `quit`. An `atexit` handler registered before every start ends only
/// the QEMU thread (`pthread_exit`) when that thread is the one exiting, so the app survives (UTMProcess.m does the
/// same with `atexit_b`).
final class QEMUEngine {
    static let shared = QEMUEngine()

    enum EngineError: LocalizedError {
        case missing(String)
        case load(String)
        case symbols
        case alreadyRunning
        case thread(Int32)

        var errorDescription: String? {
            switch self {
            case .missing(let arch): return "Bản build này không kèm engine QEMU (\(arch))."
            case .load(let message): return "Không nạp được engine QEMU: \(message)"
            case .symbols: return "Engine QEMU thiếu qemu_init / qemu_main_loop / qemu_cleanup."
            case .alreadyRunning: return "QEMU đang chạy."
            case .thread(let code): return "Không tạo được luồng QEMU (mã \(code))."
            }
        }
    }

    /// Exit report delivered on the main thread: QEMU's status and whether it ended through `exit()` (fatal / quit).
    struct ExitReport {
        let status: Int32
        let viaExit: Bool
        let initFailed: Bool
    }

    // QEMU ≥ 8 (UTM 5 ships QEMU 10): `void qemu_init(int, char **)` (exits on any error, never returns one),
    // `int qemu_main_loop(void)`, `void qemu_cleanup(int status)`. The extra envp argument is ignored by the callee.
    // `qemu_init` returns nothing: reading its "result" (x0) would be garbage, so it is not checked.
    fileprivate typealias InitFn = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Void
    fileprivate typealias MainLoopFn = @convention(c) () -> Int32
    fileprivate typealias CleanupFn = @convention(c) (Int32) -> Void

    fileprivate final class Run {
        let initFn: InitFn
        let mainLoop: MainLoopFn
        let cleanup: CleanupFn
        let argv: [UnsafeMutablePointer<CChar>?]
        let envp: [UnsafeMutablePointer<CChar>?]
        let completion: (ExitReport) -> Void
        var initFailed = false

        init(initFn: InitFn, mainLoop: MainLoopFn, cleanup: CleanupFn, arguments: [String], environment: [String],
             completion: @escaping (ExitReport) -> Void) {
            self.initFn = initFn
            self.mainLoop = mainLoop
            self.cleanup = cleanup
            self.argv = arguments.map { strdup($0) } + [nil]
            self.envp = environment.map { strdup($0) } + [nil]
            self.completion = completion
        }

        deinit {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
    }

    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private var current: Run?
    // Read by the atexit handler (any thread), so it is a plain global protected by `lock` where it matters.
    fileprivate static var qemuThread: pthread_t?
    fileprivate static var finishedThroughExit = false

    /// QEMU keeps global state that only a fresh load resets. After a clean stop the framework is unloaded (like
    /// UTM) so the next start runs its constructors again; after an `exit()` some QEMU threads may still be alive,
    /// so the image cannot be unloaded and a new start needs an app restart.
    private(set) var requiresRelaunch = false

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return current != nil
    }

    /// `<app>/Frameworks/qemu-<arch>-softmmu.framework/qemu-<arch>-softmmu` (UTM's JIT/TCG build), or with
    /// `interpreter` `qemu-tci-<arch>.framework/qemu-tci-<arch>` (UTM SE's threaded interpreter, runs without JIT;
    /// same QEMU version and the same dependency frameworks), when this build embeds it.
    static func frameworkBinary(arch: String, interpreter: Bool = false) -> String? {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return nil }
        let name = interpreter ? "qemu-tci-\(arch)" : "qemu-\(arch)-softmmu"
        let path = "\(frameworks)/\(name).framework/\(name)"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// The emulator image loaded in this process (QEMU's globals allow only one per process).
    private var loadedBinary: String?

    private func load(_ binary: String) throws {
        // Another engine was only preloaded (never started): drop it if dyld lets it go.
        if let loadedBinary, loadedBinary != binary, handle != nil, current != nil || !unloadImage() {
            throw EngineError.load("Engine QEMU khác (JIT / không JIT) đã nạp trong phiên này. Hãy đóng hẳn Cityiscoding rồi mở lại để đổi chế độ CPU.")
        }
        if handle == nil {
            guard let h = dlopen(binary, RTLD_LOCAL | RTLD_NOW) else {
                throw EngineError.load(dlerror().map { String(cString: $0) } ?? "dlopen")
            }
            handle = h
            loadedBinary = binary
        }
    }

    /// Firmware folder passed to QEMU with `-L` (edk2-aarch64-code.fd, edk2-arm-vars.fd).
    static var dataDirectory: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("qemu", isDirectory: true),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Whether the embedded emulator was built with virtio-9p (shared folders). An unknown `-fsdev` option would make
    /// `qemu_init` call exit(), which costs an app restart, so this is checked first. UTM's build keeps the 9p
    /// functions local (not exported), so `dlsym` cannot see them: the QOM type name `virtio-9p-pci` and the `local`
    /// fs driver are looked up in the binary itself instead (read once, cached).
    func supportsVirtFS(arch: String, interpreter: Bool = false) -> Bool {
        guard let binary = Self.frameworkBinary(arch: arch, interpreter: interpreter) else { return false }
        lock.lock()
        if let cached = virtFSCache[binary] { lock.unlock(); return cached }
        lock.unlock()
        var supported = false
        if let data = try? Data(contentsOf: URL(fileURLWithPath: binary), options: .alwaysMapped) {
            let device = Data("virtio-9p-pci\0".utf8)
            let fsdev = Data("fsdev\0".utf8)
            supported = data.range(of: device) != nil && data.range(of: fsdev) != nil
        }
        lock.lock()
        virtFSCache[binary] = supported
        lock.unlock()
        return supported
    }
    private var virtFSCache: [String: Bool] = [:]

    /// Loads the framework and its ~25 dependencies (dyld, signature checks, constructors) ahead of `start`, from a
    /// background thread, so the UI never stalls on it.
    func preload(arch: String, interpreter: Bool = false) throws {
        guard let binary = Self.frameworkBinary(arch: arch, interpreter: interpreter) else { throw EngineError.missing(arch) }
        lock.lock()
        defer { lock.unlock() }
        guard !requiresRelaunch else {
            throw EngineError.load("QEMU vừa dừng đột ngột trong phiên này; hãy đóng hẳn Cityiscoding rồi mở lại để chạy máy ảo.")
        }
        try load(binary)
    }

    /// Starts QEMU with `arguments` (argv[0] included). `completion` runs on the main thread when QEMU ends.
    func start(arch: String, interpreter: Bool = false, arguments: [String], environment: [String] = [],
               completion: @escaping (ExitReport) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard current == nil else { throw EngineError.alreadyRunning }
        guard !requiresRelaunch else {
            throw EngineError.load("QEMU vừa dừng đột ngột trong phiên này; hãy đóng hẳn Cityiscoding rồi mở lại để chạy máy ảo.")
        }
        guard let binary = Self.frameworkBinary(arch: arch, interpreter: interpreter) else { throw EngineError.missing(arch) }
        try load(binary)
        guard let h = handle,
              let initSym = dlsym(h, "qemu_init"),
              let loopSym = dlsym(h, "qemu_main_loop"),
              let cleanupSym = dlsym(h, "qemu_cleanup") else {
            throw EngineError.symbols
        }
        let run = Run(initFn: unsafeBitCast(initSym, to: InitFn.self),
                      mainLoop: unsafeBitCast(loopSym, to: MainLoopFn.self),
                      cleanup: unsafeBitCast(cleanupSym, to: CleanupFn.self),
                      arguments: arguments, environment: environment, completion: completion)

        // QEMU reports every fatal problem on stderr right before exit(): capture it for the user.
        QEMUStderrCapture.shared.install()
        QEMUStderrCapture.shared.beginRun()

        // Registered per start: handlers run once and are consumed by exit().
        Self.finishedThroughExit = false
        atexit(qemuAtExitHandler)

        var attr = pthread_attr_t()
        pthread_attr_init(&attr)
        defer { pthread_attr_destroy(&attr) }
        pthread_attr_setstacksize(&attr, 64 * 1024 * 1024)
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0)

        let context = Unmanaged.passRetained(run).toOpaque()
        var thread: pthread_t?
        let rc = pthread_create(&thread, &attr, { raw in
            let run = Unmanaged<QEMUEngine.Run>.fromOpaque(raw).takeUnretainedValue()
            QEMUEngine.qemuThread = pthread_self()
            let status = QEMUEngine.shared.runQEMU(run)
            QEMUEngine.shared.finish(run, status: status, viaExit: false)
            Unmanaged<QEMUEngine.Run>.fromOpaque(raw).release()
            return nil
        }, context)
        guard rc == 0, let thread else {
            Unmanaged<Run>.fromOpaque(context).release()
            throw EngineError.thread(rc)
        }
        pthread_detach(thread)
        current = run
    }

    private func runQEMU(_ run: Run) -> Int32 {
        var argv = run.argv
        var envp = run.envp
        let argc = Int32(run.argv.count - 1)
        argv.withUnsafeMutableBufferPointer { a in
            envp.withUnsafeMutableBufferPointer { e in
                run.initFn(argc, a.baseAddress, e.baseAddress)
            }
        }
        let status = run.mainLoop()
        run.cleanup(status)
        return status
    }

    /// Called on the QEMU thread, either after a normal return or from the atexit handler.
    fileprivate func finish(_ run: Run?, status: Int32, viaExit: Bool) {
        lock.lock()
        let finished = run ?? current
        if finished === current { current = nil }
        Self.qemuThread = nil
        lock.unlock()
        guard let finished else { return }
        let report = ExitReport(status: status, viaExit: viaExit, initFailed: finished.initFailed)
        DispatchQueue.main.async { [weak self] in
            self?.unloadAfterRun(viaExit: viaExit)
            finished.completion(report)
        }
    }

    private func unloadAfterRun(viaExit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard current == nil else { return }
        if viaExit {
            requiresRelaunch = true
            return
        }
        // QEMU can only start again from a freshly loaded image. dyld keeps some images loaded after `dlclose`
        // (thread-local variables); starting QEMU on its old global state crashes the app, so ask for a relaunch.
        if !unloadImage() { requiresRelaunch = true }
    }

    /// `dlclose` and check that the image really left the process. Call with `lock` held.
    private func unloadImage() -> Bool {
        guard let h = handle, let binary = loadedBinary else { return true }
        dlclose(h)
        if let still = dlopen(binary, RTLD_NOLOAD | RTLD_NOW) {
            dlclose(still)
            handle = dlopen(binary, RTLD_LOCAL | RTLD_NOW)
            return false
        }
        handle = nil
        loadedBinary = nil
        return true
    }

    fileprivate func finishFromExit() {
        finish(nil, status: 1, viaExit: true)
    }
}

/// atexit handler: when QEMU's own thread calls exit(), end that thread only and keep the app alive.
private func qemuAtExitHandler() {
    guard let thread = QEMUEngine.qemuThread, pthread_equal(pthread_self(), thread) != 0 else { return }
    QEMUEngine.finishedThroughExit = true
    QEMUEngine.shared.finishFromExit()
    pthread_exit(nil)
}

/// Captures this process's stderr (fd 2) through a pipe, the way UTM's QEMU logging does: QEMU prints the reason for
/// every fatal error (bad option, memory, TCG buffer, firmware size…) on stderr right before it calls exit(), and
/// without this the app only knew "QEMU stopped". Everything is still forwarded to the original stderr.
final class QEMUStderrCapture: @unchecked Sendable {
    static let shared = QEMUStderrCapture()

    private let queue = DispatchQueue(label: "3012.qemu.stderr")
    private var installed = false
    private var readFD: Int32 = -1
    private var originalFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var runText = Data()
    private var pending = Data()
    /// Called on the main thread with each complete line QEMU printed during the current run.
    var onLine: ((String) -> Void)?

    func install() {
        queue.sync {
            guard !installed else { return }
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { return }
            let original = dup(STDERR_FILENO)
            guard original >= 0, dup2(fds[1], STDERR_FILENO) >= 0 else {
                close(fds[0]); close(fds[1])
                if original >= 0 { close(original) }
                return
            }
            close(fds[1])
            setvbuf(stderr, nil, _IONBF, 0)
            let flags = fcntl(fds[0], F_GETFL)
            _ = fcntl(fds[0], F_SETFL, flags | O_NONBLOCK)
            readFD = fds[0]
            originalFD = original
            installed = true
            let src = DispatchSource.makeReadSource(fileDescriptor: fds[0], queue: queue)
            src.setEventHandler { [weak self] in self?.readAvailable() }
            src.resume()
            source = src
        }
    }

    /// Starts a new run: earlier output is no longer reported.
    func beginRun() {
        queue.sync {
            readAvailable()
            runText.removeAll()
            pending.removeAll()
        }
    }

    /// Everything QEMU printed during the current run (after reading what is still in the pipe).
    func runOutput() -> String {
        queue.sync {
            readAvailable()
            return String(decoding: runText, as: UTF8.self)
        }
    }

    /// On `queue`.
    private func readAvailable() {
        guard readFD >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(readFD, &buffer, buffer.count)
            guard n > 0 else { break }
            if originalFD >= 0 { _ = buffer.withUnsafeBufferPointer { write(originalFD, $0.baseAddress, n) } }
            let chunk = Data(buffer[0..<n])
            runText.append(chunk)
            if runText.count > 64 * 1024 { runText.removeFirst(runText.count - 48 * 1024) }
            pending.append(chunk)
            var lines: [String] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(line) }
            }
            if pending.count > 4096 { pending.removeAll() }
            if !lines.isEmpty, let handler = onLine {
                DispatchQueue.main.async { lines.forEach(handler) }
            }
        }
    }
}
