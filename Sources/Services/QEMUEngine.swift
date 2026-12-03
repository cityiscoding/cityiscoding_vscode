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

    // QEMU and its dependencies keep process-global state even after qemu_cleanup. Never unload a started image.
    private var relaunchNeeded = false
    private var hasStarted = false
    var requiresRelaunch: Bool {
        lock.lock(); defer { lock.unlock() }
        return relaunchNeeded
    }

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
        // Even a preloaded image may register callbacks in shared dependencies. Do not dlclose it to change engines.
        if let loadedBinary, loadedBinary != binary {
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
        guard !relaunchNeeded else {
            throw EngineError.load("QEMU đã kết thúc trong phiên này; hãy đóng hẳn Cityiscoding rồi mở lại để chạy máy ảo.")
        }
        try load(binary)
    }

    /// Starts QEMU with `arguments` (argv[0] included). `completion` runs on the main thread when QEMU ends.
    func start(arch: String, interpreter: Bool = false, arguments: [String], environment: [String] = [],
               completion: @escaping (ExitReport) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard current == nil else { throw EngineError.alreadyRunning }
        guard !relaunchNeeded else {
            throw EngineError.load("QEMU đã kết thúc trong phiên này; hãy đóng hẳn Cityiscoding rồi mở lại để chạy máy ảo.")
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
        // User-initiated, not user-interactive: QEMU runs its main loop and starts its vCPU threads from here, and up to
        // four TCG threads busy at 100% on the UI's own class left the scheduler no reason to prefer the UI thread, so
        // scrolling and typing stuttered while the VM worked. The VM still gets the performance cores; it now yields
        // to the UI when they compete.
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0)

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
        hasStarted = true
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
        if finished === current {
            current = nil
            relaunchNeeded = hasStarted
        }
        Self.qemuThread = nil
        lock.unlock()
        guard let finished else { return }
        let report = ExitReport(status: status, viaExit: viaExit, initFailed: finished.initFailed)
        DispatchQueue.main.async {
            finished.completion(report)
        }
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

/// Compatibility facade: the application owns stdout/stderr redirection exactly once, from launch.
final class QEMUStderrCapture: @unchecked Sendable {
    static let shared = QEMUStderrCapture()
    var onLine: ((String) -> Void)? {
        get { ProcessDiagnosticCapture.shared.onStderrLine }
        set { ProcessDiagnosticCapture.shared.onStderrLine = newValue }
    }
    func install() { ProcessDiagnosticCapture.shared.install() }
    func beginRun() { ProcessDiagnosticCapture.shared.beginStderrRun() }
    func runOutput() -> String { ProcessDiagnosticCapture.shared.stderrRunOutput() }
}
