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

    fileprivate typealias InitFn = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    fileprivate typealias VoidFn = @convention(c) () -> Void

    fileprivate final class Run {
        let initFn: InitFn
        let mainLoop: VoidFn
        let cleanup: VoidFn
        let argv: [UnsafeMutablePointer<CChar>?]
        let envp: [UnsafeMutablePointer<CChar>?]
        let completion: (ExitReport) -> Void
        var initFailed = false

        init(initFn: InitFn, mainLoop: VoidFn, cleanup: VoidFn, arguments: [String], environment: [String],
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

    /// `<app>/Frameworks/qemu-<arch>-softmmu.framework/qemu-<arch>-softmmu`, when this build embeds it.
    static func frameworkBinary(arch: String) -> String? {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return nil }
        let name = "qemu-\(arch)-softmmu"
        let path = "\(frameworks)/\(name).framework/\(name)"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// Firmware folder passed to QEMU with `-L` (edk2-aarch64-code.fd, edk2-arm-vars.fd).
    static var dataDirectory: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("qemu", isDirectory: true),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Whether the embedded emulator was built with virtio-9p (shared folders). An unknown `-fsdev` option would make
    /// `qemu_init` call exit(), which costs an app restart, so the symbols are checked first. Hidden symbols read as
    /// "not supported": the VM then runs without shared folders instead of failing.
    func supportsVirtFS(arch: String) -> Bool {
        guard let binary = Self.frameworkBinary(arch: arch) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if handle == nil, !requiresRelaunch {
            handle = dlopen(binary, RTLD_LOCAL | RTLD_NOW)
        }
        guard let h = handle else { return false }
        let names: [String] = ["v9fs_device_realize_common", "pdu_submit", "qemu_fsdev_add"]
        return names.contains { name in dlsym(h, name) != nil }
    }

    /// Loads the framework and its ~25 dependencies (dyld, signature checks, constructors) ahead of `start`, from a
    /// background thread, so the UI never stalls on it.
    func preload(arch: String) throws {
        guard let binary = Self.frameworkBinary(arch: arch) else { throw EngineError.missing(arch) }
        lock.lock()
        defer { lock.unlock() }
        guard !requiresRelaunch else {
            throw EngineError.load("QEMU vừa dừng đột ngột trong phiên này; hãy đóng hẳn 3012 rồi mở lại để chạy máy ảo.")
        }
        if handle == nil {
            guard let h = dlopen(binary, RTLD_LOCAL | RTLD_NOW) else {
                throw EngineError.load(dlerror().map { String(cString: $0) } ?? "dlopen")
            }
            handle = h
        }
    }

    /// Starts QEMU with `arguments` (argv[0] included). `completion` runs on the main thread when QEMU ends.
    func start(arch: String, arguments: [String], environment: [String] = [],
               completion: @escaping (ExitReport) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard current == nil else { throw EngineError.alreadyRunning }
        guard !requiresRelaunch else {
            throw EngineError.load("QEMU vừa dừng đột ngột trong phiên này; hãy đóng hẳn 3012 rồi mở lại để chạy máy ảo.")
        }
        guard let binary = Self.frameworkBinary(arch: arch) else { throw EngineError.missing(arch) }

        if handle == nil {
            guard let h = dlopen(binary, RTLD_LOCAL | RTLD_NOW) else {
                throw EngineError.load(dlerror().map { String(cString: $0) } ?? "dlopen")
            }
            handle = h
        }
        guard let h = handle,
              let initSym = dlsym(h, "qemu_init"),
              let loopSym = dlsym(h, "qemu_main_loop"),
              let cleanupSym = dlsym(h, "qemu_cleanup") else {
            throw EngineError.symbols
        }
        let run = Run(initFn: unsafeBitCast(initSym, to: InitFn.self),
                      mainLoop: unsafeBitCast(loopSym, to: VoidFn.self),
                      cleanup: unsafeBitCast(cleanupSym, to: VoidFn.self),
                      arguments: arguments, environment: environment, completion: completion)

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
            QEMUEngine.shared.runQEMU(run)
            QEMUEngine.shared.finish(run, status: 0, viaExit: false)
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

    private func runQEMU(_ run: Run) {
        var argv = run.argv
        var envp = run.envp
        let argc = Int32(run.argv.count - 1)
        let rc = argv.withUnsafeMutableBufferPointer { a in
            envp.withUnsafeMutableBufferPointer { e in
                run.initFn(argc, a.baseAddress, e.baseAddress)
            }
        }
        if rc != 0 {
            run.initFailed = true
            return
        }
        run.mainLoop()
        run.cleanup()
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
        if let h = handle {
            dlclose(h)
            handle = nil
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
