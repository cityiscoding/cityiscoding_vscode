import Foundation
import UIKit
import CryptoKit
import os

/// QEMU virtual machines (docs/qemu-plan.md).
///
/// A VM is a folder `Documents/VMs/<name>.3012vm/` (visible in the Files app):
///  - `config.json`   — architecture, RAM, CPU count, disk size, install state;
///  - `disk.img`      — the VM's hard disk, a sparse raw image (takes real space only as the guest writes to it);
///  - `efi-vars.fd`   — the UEFI variable store (boot entries survive reboots);
///  - `installer.iso` — the boot ISO (removable once the system is installed on the disk).
///
/// The *primary* VM is the one Cityiscoding uses as its terminal: the first-run setup installs a command-line Linux (Alpine)
/// from an ISO onto `disk.img` and from then on every terminal tab, the extension host, the agent's commands and the
/// Claude Code CLI run inside it over SSH (`VMGuestSSH`). Nothing runs from RAM: the system lives on the disk image.
public struct VirtualMachineConfig: Codable, Identifiable, Equatable {
    public enum Architecture: String, Codable, CaseIterable, Identifiable {
        case x86_64
        case aarch64
        public var id: String { rawValue }
        public var title: String { self == .x86_64 ? "x86_64 (PC)" : "ARM64 (aarch64)" }
    }

    /// Terminal VMs run headless and power the editor's terminal; desktop VMs show their screen.
    public enum Mode: String, Codable { case terminal, desktop }

    public var id: UUID
    public var name: String
    public var architecture: Architecture
    public var memoryMB: Int
    public var cpuCount: Int
    public var diskSizeGB: Int
    public var hasInstaller: Bool
    public var installerName: String?
    public var createdAt: Date
    /// The operating system is installed on `disk.img` (the VM boots from the disk, not from the ISO).
    public var installed: Bool
    /// Host port forwarded to the guest's SSH server (127.0.0.1 only).
    public var sshPort: Int
    /// `LinuxDistro.id` of a terminal VM.
    public var distro: String
    /// "raw" (ISO installs) or "qcow2" (cloud images).
    public var diskFormat: String
    public var mode: Mode
    public var desktopOS: DesktopVMProfile.GuestOS
    /// Terminal VMs: at each start the guest gets as much RAM as the iPhone can spare right then (never below
    /// `memoryMB`'s floor for the distro). Off once the user sets RAM by hand.
    public var autoMemory: Bool

    public init(id: UUID, name: String, architecture: Architecture, memoryMB: Int, cpuCount: Int, diskSizeGB: Int,
                hasInstaller: Bool, installerName: String?, createdAt: Date, installed: Bool = false, sshPort: Int = 22022,
                distro: String = "alpine", diskFormat: String = "raw", mode: Mode = .terminal,
                desktopOS: DesktopVMProfile.GuestOS = .linux, autoMemory: Bool = true) {
        self.id = id
        self.name = name
        self.architecture = architecture
        self.memoryMB = memoryMB
        self.cpuCount = cpuCount
        self.diskSizeGB = diskSizeGB
        self.hasInstaller = hasInstaller
        self.installerName = installerName
        self.createdAt = createdAt
        self.installed = installed
        self.sshPort = sshPort
        self.distro = distro
        self.diskFormat = diskFormat
        self.mode = mode
        self.desktopOS = desktopOS
        self.autoMemory = autoMemory
    }

    // VMs created by the previous build have no `installed` / `sshPort`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        architecture = try c.decode(Architecture.self, forKey: .architecture)
        memoryMB = try c.decode(Int.self, forKey: .memoryMB)
        cpuCount = try c.decode(Int.self, forKey: .cpuCount)
        diskSizeGB = try c.decode(Int.self, forKey: .diskSizeGB)
        hasInstaller = try c.decodeIfPresent(Bool.self, forKey: .hasInstaller) ?? false
        installerName = try c.decodeIfPresent(String.self, forKey: .installerName)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed) ?? false
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 22022
        distro = try c.decodeIfPresent(String.self, forKey: .distro) ?? "alpine"
        diskFormat = try c.decodeIfPresent(String.self, forKey: .diskFormat) ?? "raw"
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .terminal
        desktopOS = try c.decodeIfPresent(DesktopVMProfile.GuestOS.self, forKey: .desktopOS) ?? .linux
        autoMemory = try c.decodeIfPresent(Bool.self, forKey: .autoMemory) ?? true
    }

    public var linuxDistro: LinuxDistro { LinuxDistro.find(distro) }
    /// A cloud image still waiting for its first boot (it reads the `cidata` seed and grows the disk then).
    public var needsCloudSeed: Bool { mode == .terminal && !installed && linuxDistro.kind == .cloudImage }
}

@MainActor
public final class VirtualMachineService: ObservableObject {
    public static let shared = VirtualMachineService()

    public enum EngineStatus: Equatable {
        case missing
        case bundled(targets: [String])

        public var isAvailable: Bool {
            if case .bundled = self { return true }
            return false
        }
    }

    public enum RunState: Equatable {
        case stopped
        case starting
        case running
        case stopping
        case failed(String)

        public var isActive: Bool { self == .starting || self == .running || self == .stopping }
    }

    @Published public private(set) var machines: [VirtualMachineConfig] = []
    @Published public private(set) var busyMessage: String = ""
    @Published public var lastError: String = ""
    @Published public private(set) var runState: RunState = .stopped
    @Published public private(set) var runningID: UUID?
    /// Last part of the serial console as text (ANSI removed), for exit reports and the emergency-prompt check.
    /// Not published: it changes with every console chunk, and IDEShell observes this service, so publishing it made
    /// the whole IDE recompute its body for each line a booting guest printed. No view reads it.
    public private(set) var consoleTail: String = ""

    /// Raw serial console output since the VM started (bounded), so a console view opened late can replay it.
    public private(set) var consoleBuffer: [UInt8] = []
    private var consoleListeners: [UUID: ([UInt8]) -> Void] = [:]
    private var consoleControlListeners: [UUID: ([UInt8]) -> Void] = [:]
    private var console: UnixSocketStream?
    private var qmp: UnixSocketStream?
    private var qmpClient: QMPClient?
    private var socketTask: Task<Void, Never>?
    private var connectionGeneration = UUID()
    @Published public private(set) var startupFailure: String?
    private var startedProcessCount = false
    private var pendingResize: Int64?
    private var lastEmergencyEnter = Date.distantPast
    @Published public private(set) var startInFlight = false
    /// What QEMU printed on stderr before it last stopped with an error, plus Cityiscoding's reading of it (shown by the
    /// setup screen; the full text is also in `Documents/VMs/qemu-last.log`).
    @Published public private(set) var lastExitDetail: String = ""
    /// Smaller translation cache after QEMU failed to allocate it (kept across launches).
    private static let reducedTBKey = "3012.vm.reducedTB"

    // MARK: CPU mode (JIT / no JIT)

    /// How the terminal VM executes guest code. JIT (the TCG build, via StikDebug / StosDebug / TrollStore) is
    /// fastest; without JIT the interpreter build (QEMU's threaded TCI) runs the same VM and disk, slower.
    public enum CPUMode: String, CaseIterable, Identifiable {
        case automatic, jit, interpreter
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .automatic: return "Tự động"
            case .jit: return "Luôn dùng JIT"
            case .interpreter: return "Không JIT"
            }
        }
    }
    private static let cpuModeKey = "3012.vm.cpuMode"
    private static let jitFailedKey = "3012.vm.jitFailedAt"
    /// Set while a JIT start has not printed anything yet; still set at the next launch = the app died in it.
    private static let jitStartingKey = "3012.vm.jitStarting"
    private static let jitCrashedKey = "3012.vm.jitCrashedAt"
    private var jitStartUnproven = false
    /// Why the VM was moved to the interpreter after a crash (shown above the terminal).
    @Published public private(set) var jitCrashNote = ""

    private var jitCrashedRecently: Bool {
        let crashed = UserDefaults.standard.double(forKey: Self.jitCrashedKey)
        return crashed > 0 && Date().timeIntervalSince1970 - crashed < 12 * 3600
    }

    private func forgetJITCrash() {
        UserDefaults.standard.removeObject(forKey: Self.jitCrashedKey)
        jitCrashNote = ""
    }

    private func noteCrashedJITStart() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.jitStartingKey) {
            defaults.removeObject(forKey: Self.jitStartingKey)
            defaults.set(Date().timeIntervalSince1970, forKey: Self.jitCrashedKey)
        }
        if jitCrashedRecently {
            jitCrashNote = "Lần trước app bị tắt đúng lúc khởi động máy ảo bằng JIT, nên máy ảo tạm chạy không JIT (an toàn, chậm hơn). Muốn thử lại JIT: Cài đặt → Máy ảo → Chế độ CPU → “Luôn dùng JIT”."
        }
    }

    private func setJITStartPending(_ pending: Bool) {
        jitStartUnproven = pending
        if pending {
            UserDefaults.standard.set(true, forKey: Self.jitStartingKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.jitStartingKey)
            // The JIT script detached at QEMU's brk #0x69 (or the start ended): log what it reported. Nothing is
            // released here: a line QEMU prints on stderr lands here too, and that can come before its brk #0x69,
            // while the script must still be attached to prepare the code buffer (engineDidExit releases it).
            JITStatusService.shared.collectScriptReport()
        }
        // The point is to survive a crash a moment later.
        UserDefaults.standard.synchronize()
    }
    @Published public var cpuMode: CPUMode = CPUMode(rawValue: UserDefaults.standard.string(forKey: "3012.vm.cpuMode") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(cpuMode.rawValue, forKey: Self.cpuModeKey) }
    }
    /// The running (or last started) VM uses the interpreter build.
    @Published public private(set) var runningWithoutJIT = false
    // MARK: Shared folders (iPhone ↔ Linux)

    public enum ShareStatus: Equatable {
        case unknown, checking
        case ok([String])
        /// QEMU runs without virtio-9p: nothing is shared until the VM is restarted with a build that has it.
        case notShared(String)
        case failed(String)
    }
    @Published public private(set) var shareStatus: ShareStatus = .unknown
    /// The guest hooks (share mounts, profile) ran after this boot; terminal shells wait for it so their working
    /// folder is the shared folder and not the disk directory hidden under the mount.
    @Published public private(set) var guestHooksReady = false
    @Published public private(set) var runningWithShares = false
    /// The running VM booted its installer disc (a live system, cache=unsafe): nothing on it needs a clean shutdown.
    public private(set) var runningFromInstaller = false

    public func markGuestHooksReady() { guestHooksReady = true }

    /// Guest folder of each share tag.
    static let shareGuestPaths: [String: String] = [
        "documents": "/documents", "ext3012": "/opt/3012-ext", "home3012": "/root",
        "syshome3012": "/home", "www3012": "/var/www", "srv3012": "/srv",
    ]

    /// Proves the sharing works end to end: the guest writes a token into every shared folder and the app reads it
    /// from the matching iPhone folder. A failed mount is retried once by re-running the guest hooks.
    public func checkShares(retry: Bool = true) async {
        guard runState.isActive, let id = runningID, let vm = machines.first(where: { $0.id == id }) else { return }
        guard runningWithShares else {
            shareStatus = .notShared("Engine QEMU của bản build này không có virtio-9p, nên thư mục Linux và iPhone không được nối. File chỉ nằm trong disk.img của máy ảo.")
            return
        }
        shareStatus = .checking
        let token = UUID().uuidString
        let folders = sharedFolders(for: vm).filter { Self.shareGuestPaths[$0.tag] != nil }
        var script = "tags=$(cat /sys/bus/virtio/drivers/9pnet_virtio/*/mount_tag 2>/dev/null | tr '\\000' ' ')\necho \"tags:$tags\"\n"
        for folder in folders {
            let dir = Self.shareGuestPaths[folder.tag] ?? ""
            script += "if mountpoint -q \(dir) && printf %s '\(token)' > \(dir)/.cityiscoding-sync-check 2>/dev/null; then echo 'ok:\(folder.tag)'; else echo 'bad:\(folder.tag)'; fi\n"
        }
        let result = await VMGuestSSH.shared.run(script, timeout: 60)
        var good: [String] = []
        var bad: [String] = []
        for folder in folders {
            let file = folder.url.appendingPathComponent(".cityiscoding-sync-check")
            let seen = (try? String(contentsOf: file, encoding: .utf8)) == token
            try? FileManager.default.removeItem(at: file)
            if result.output.contains("ok:\(folder.tag)") && seen { good.append(Self.shareGuestPaths[folder.tag] ?? folder.tag) } else { bad.append(folder.tag) }
        }
        let checkFiles = Self.shareGuestPaths.values.map { $0 + "/.cityiscoding-sync-check" }.joined(separator: " ")
        _ = await VMGuestSSH.shared.run("rm -f " + checkFiles, timeout: 30)
        if bad.isEmpty {
            shareStatus = .ok(good)
            return
        }
        if retry {
            await VMGuestSetup.refreshGuestHooks()
            await checkShares(retry: false)
            return
        }
        let tags = result.output.components(separatedBy: "\n").first { $0.hasPrefix("tags:") }.map { String($0.dropFirst(5)) } ?? ""
        let missing = bad.map { Self.shareGuestPaths[$0] ?? $0 }.joined(separator: ", ")
        if tags.trimmingCharacters(in: .whitespaces).isEmpty {
            shareStatus = .failed("Máy ảo không thấy thiết bị chia sẻ 9p (\(missing)). Hãy khởi động lại máy ảo (đóng hẳn app rồi mở lại).")
        } else {
            shareStatus = .failed("Chưa gắn được thư mục chia sẻ: \(missing). Bấm “Gắn lại”.")
        }
    }

    /// JIT turned on while the VM keeps running with the interpreter (an engine is loaded once per process).
    @Published public private(set) var jitUpgradeAvailable = false
    @Published public private(set) var switchingToJIT = false

    /// Called when JIT becomes active (launch, StikDebug/StosDebug attach, TrollStore). The next start uses JIT:
    /// an old JIT failure is forgotten and a "Không JIT" choice made while JIT was missing goes back to automatic.
    public func jitBecameAvailable() {
        UserDefaults.standard.removeObject(forKey: Self.jitFailedKey)
        if cpuMode == .interpreter { cpuMode = .automatic }
        jitUpgradeAvailable = runState.isActive && runningWithoutJIT
        if jitUpgradeAvailable {
            // The no-JIT engine already runs in this process (one engine per process): the debugger that just
            // attached cannot serve it. Let it go if it answers the detach call (Cityiscoding's script, or a
            // universal.js that took its handler); the upgrade relaunches anyway.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard self.runState.isActive, self.runningWithoutJIT else { return }
                JITStatusService.shared.releaseDebuggerIfUnneeded(reason: "the VM already runs without JIT in this process")
            }
        }
    }

    /// Stops the interpreter VM cleanly and relaunches the app so the VM boots with the JIT engine (the same disk).
    /// QEMU cannot swap engines inside one process, so the app has to start again: StikDebug / StosDebug relaunch
    /// it with JIT; otherwise the user reopens it.
    public func applyCPUMode(_ mode: CPUMode) async {
        guard !switchingToJIT else { return }
        switchingToJIT = true
        defer { switchingToJIT = false }
        cpuMode = mode
        if mode != .interpreter { UserDefaults.standard.removeObject(forKey: Self.jitFailedKey) }
        if mode == .jit { forgetJITCrash() }
        AlpineTerminalManager.shared.persistSessions()
        _ = await AlpinePersistenceService.shared.saveNow(reason: "cpu-mode")
        if runState.isActive {
            busyMessage = mode == .interpreter ? "Đang tắt máy ảo để chuyển sang không JIT…" : "Đang tắt máy ảo để chuyển sang JIT…"
            await flushGuest()
            await stop()
            _ = await waitForExit(timeout: 25)
        }
        busyMessage = ""
        if mode == .jit {
            // iOS 26 (TXM): the relaunch request carries the script; a second request here would race it.
            if !JITStatusService.shared.usesScript { JITStatusService.shared.requestForVirtualMachine() }
            busyMessage = "Đang mở lại Cityiscoding với JIT…"
            JITStatusService.shared.relaunchWithJIT()
            return
        }
        // iOS 26 (TXM): the start below asks StikDebug / StosDebug by itself, with the script that serves QEMU.
        if mode == .automatic, !JITStatusService.shared.usesScript {
            JITStatusService.shared.refresh()
            if !JITStatusService.shared.isEnabled { JITStatusService.shared.requestForVirtualMachine() }
        }
        guard let vm = primary, vm.installed else { return }
        do {
            try await start(vm, bootInstaller: false)
            _ = await AlpineRuntimeService.shared.prepare()
        } catch {
            lastError = error.localizedDescription
            busyMessage = error.localizedDescription
        }
    }

    public func switchToJIT() async {
        guard !switchingToJIT else { return }
        switchingToJIT = true
        cpuMode = .automatic
        UserDefaults.standard.removeObject(forKey: Self.jitFailedKey)
        forgetJITCrash()
        AlpineTerminalManager.shared.persistSessions()
        _ = await AlpinePersistenceService.shared.saveNow(reason: "switch-to-jit")
        if runState.isActive {
            busyMessage = "Đang tắt máy ảo (lưu dữ liệu) để chuyển sang JIT…"
            await flushGuest()
            await stop()
        }
        busyMessage = "Đang mở lại Cityiscoding với JIT…"
        JITStatusService.shared.relaunchWithJIT()
    }

    /// This build embeds the no-JIT engine for `arch`.
    public func interpreterAvailable(_ arch: VirtualMachineConfig.Architecture = .aarch64) -> Bool {
        QEMUEngine.frameworkBinary(arch: arch.rawValue, interpreter: true) != nil
    }

    /// Whether the next start should skip JIT. Automatic: JIT when it is on already, or when StikDebug / StosDebug
    /// is installed and no JIT request failed in the last 12 hours; otherwise the interpreter, without waiting.
    func plannedInterpreter(for arch: VirtualMachineConfig.Architecture) -> Bool {
        guard interpreterAvailable(arch) else { return false }
        switch cpuMode {
        case .interpreter: return true
        case .jit: return false
        case .automatic:
            if jitCrashedRecently { return true }
            let jit = JITStatusService.shared
            jit.refresh()
            if jit.state == .entitled { return false }
            // JIT active now (also TXM: prepareForQEMU asks for the fresh attach and falls back if it fails).
            if jit.isEnabled { return false }
            guard jit.activeEnabler != nil else { return true }
            let failed = UserDefaults.standard.double(forKey: Self.jitFailedKey)
            return failed > 0 && Date().timeIntervalSince1970 - failed < 12 * 3600
        }
    }

    /// Engines the VM can start with right now (for the setup screen).
    public var cpuSummary: String {
        let interpreter = interpreterAvailable()
        let jit = JITStatusService.shared
        if jit.state == .entitled || (!jit.usesScript && jit.isEnabled) { return "JIT đang bật: máy ảo chạy nhanh nhất." }
        if !interpreter { return "Bản build này chỉ có engine JIT: cần StikDebug / StosDebug / TrollStore." }
        switch cpuMode {
        case .interpreter: return "Chạy không JIT (trình thông dịch): chậm hơn JIT nhiều lần, nhưng không cần StikDebug. Khi có JIT, đổi sang Tự động để nhanh hơn với cùng máy ảo."
        case .jit: return "Luôn xin JIT qua StikDebug / StosDebug trước khi khởi động."
        case .automatic:
            return jit.activeEnabler == nil
                ? "Không thấy StikDebug / StosDebug: máy ảo chạy không JIT. Cài và bật JIT sau này, cùng máy ảo sẽ chạy nhanh hơn."
                : "Có \(jit.activeEnabler?.title ?? "StikDebug"): Cityiscoding xin JIT trước; nếu không được sẽ tự chạy không JIT."
        }
    }

    private static let primaryKey = "3012.vm.primary"

    private init() {
        defer { startThermalGovernor() }
        resolveStorage()
        if let scopedStorage {
            // Older builds kept the guest's /root and /home next to the disks in the picked folder.
            LinuxStorageLayout.foldVMFolders(in: scopedStorage.appendingPathComponent("Linux", isDirectory: true),
                                             documents: Self.appDocuments, preferred: nil)
        }
        reload()
        rememberPrimaryName()
        noteCrashedJITStart()
        // Guest page cache → disk image before iOS may suspend or end the app (the guest also flushes every ~1 s).
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in await VirtualMachineService.shared.flushGuest() }
            }
        }
    }

    /// `sync` in the guest, inside a background task so it can finish after the app left the screen.
    public func flushGuest() async {
        guard runState == .running else { return }
        // Only terminal VMs carry the app's SSH key; on a desktop VM the call waited its whole timeout for nothing.
        guard runningMachine?.mode != .desktop else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "3012.vm.sync")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        _ = await VMGuestSSH.shared.run("sync", timeout: 8)
    }

    // MARK: - Paths

    // MARK: - Storage folder (virtual disks) and the shared Linux home

    private static let storageBookmarkKey = "3012.vm.storageBookmark"
    private static let storageNameKey = "3012.vm.storageName"
    /// A folder inside the app's own Documents is remembered by its relative path (no bookmark needed; bookmark
    /// creation is what fails on many re-signed installs).
    private static let storageRelativeKey = "3012.vm.storageRelativePath"
    /// A folder picked in Files (security-scoped, kept open while the app runs); nil = the app's own folder.
    private var scopedStorage: URL?
    @Published public private(set) var storageNote = ""
    @Published public private(set) var relocating = false

    /// The app's own folder in Files ("On My iPhone › Cityiscoding").
    public static var appDocuments: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Folder that holds `VMs/` (disk images, ISO cache).
    public var storageFolder: URL { scopedStorage ?? Self.appDocuments }
    public var usesCustomStorage: Bool { scopedStorage != nil }
    public var storageDisplayName: String {
        if let scopedStorage {
            return (UserDefaults.standard.string(forKey: Self.storageNameKey) ?? scopedStorage.lastPathComponent)
        }
        return "Tệp › Trên iPhone › " + AppBrand.name + " (thư mục ẩn .VMs)"
    }

    public var rootDirectory: URL { Self.vmsDirectory(in: storageFolder) }

    /// `VMs/` in a folder the user picked; the hidden `.VMs/` in the app's own folder, which only shows the Linux
    /// folders (root, home, var).
    nonisolated static func vmsDirectory(in folder: URL) -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if folder.standardizedFileURL.path == documents.standardizedFileURL.path {
            return LinuxStorageLayout.vmBundles(in: documents)
        }
        return folder.appendingPathComponent("VMs", isDirectory: true)
    }

    /// The guest's home folder (~, /root) is always a folder on the iPhone (Files › Cityiscoding › root) instead of
    /// living only inside disk.img: every project lives there, and switching distro keeps your files.
    public var linuxHomesShared: Bool { true }

    /// Documents/root (= /root). Stays in the app's folder even when the disks are stored elsewhere.
    public var linuxHomeDirectory: URL { LinuxStorageLayout.home(in: Self.appDocuments) }

    private func resolveStorage() {
        if let relative = UserDefaults.standard.string(forKey: Self.storageRelativeKey), !relative.isEmpty {
            let url = Self.appDocuments.appendingPathComponent(relative, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            scopedStorage = url
            return
        }
        guard let data = UserDefaults.standard.data(forKey: Self.storageBookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            storageNote = "Không mở lại được thư mục lưu máy ảo đã chọn; đang dùng thư mục của app."
            return
        }
        _ = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.storageBookmarkKey)
        }
        scopedStorage = url
    }

    /// Picks where virtual disks live: a folder from Files (nil = the app's own folder). Only while no VM runs;
    /// existing VMs are moved along when `moveExisting` (a copy when the folders are on different volumes).
    public func setStorageFolder(_ picked: URL?, moveExisting: Bool) async {
        guard !runState.isActive, !relocating else {
            storageNote = "Hãy tắt máy ảo trước khi đổi thư mục lưu."
            return
        }
        let oldFolder = storageFolder
        let documentsPath = Self.appDocuments.resolvingSymlinksInPath().standardizedFileURL.path
        let pickedPath = picked?.resolvingSymlinksInPath().standardizedFileURL.path ?? ""
        let linuxPath = LinuxStorageLayout.legacyLinux(in: Self.appDocuments).resolvingSymlinksInPath().standardizedFileURL.path
        if picked != nil, pickedPath == documentsPath || pickedPath == linuxPath {
            // The app's own folder = the default location.
            return await setStorageFolder(nil, moveExisting: moveExisting)
        }
        if let picked, pickedPath.hasPrefix(documentsPath + "/") {
            let relative = String(pickedPath.dropFirst(documentsPath.count + 1))
            UserDefaults.standard.set(relative, forKey: Self.storageRelativeKey)
            UserDefaults.standard.removeObject(forKey: Self.storageBookmarkKey)
            UserDefaults.standard.set(picked.lastPathComponent, forKey: Self.storageNameKey)
            scopedStorage?.stopAccessingSecurityScopedResource()
            scopedStorage = Self.appDocuments.appendingPathComponent(relative, isDirectory: true)
        } else if let picked {
            _ = picked.startAccessingSecurityScopedResource()
            guard let bookmark = (try? picked.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
                    ?? (try? picked.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)) else {
                storageNote = "Không lưu được quyền truy cập thư mục này (bản cài ký lại thường bị). Hãy chọn một thư mục bên trong Tệp › Trên iPhone › \(AppBrand.name)."
                return
            }
            UserDefaults.standard.removeObject(forKey: Self.storageRelativeKey)
            UserDefaults.standard.set(bookmark, forKey: Self.storageBookmarkKey)
            UserDefaults.standard.set(picked.lastPathComponent, forKey: Self.storageNameKey)
            _ = picked.startAccessingSecurityScopedResource()
            if let previous = scopedStorage, previous != picked { previous.stopAccessingSecurityScopedResource() }
            scopedStorage = picked
        } else {
            UserDefaults.standard.removeObject(forKey: Self.storageBookmarkKey)
            UserDefaults.standard.removeObject(forKey: Self.storageRelativeKey)
            UserDefaults.standard.removeObject(forKey: Self.storageNameKey)
            scopedStorage?.stopAccessingSecurityScopedResource()
            scopedStorage = nil
        }
        let newFolder = storageFolder
        guard moveExisting, oldFolder.standardizedFileURL != newFolder.standardizedFileURL else {
            storageNote = "Máy ảo mới sẽ được lưu ở: \(storageDisplayName)."
            reload()
            return
        }
        relocating = true
        storageNote = "Đang chuyển máy ảo sang thư mục mới…"
        let moved = await Task.detached(priority: .userInitiated) { () -> String in
            let fm = FileManager.default
            var problems: [String] = []
            let from = Self.vmsDirectory(in: oldFolder)
            let to = Self.vmsDirectory(in: newFolder)
            let items = (try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil)) ?? []
            try? fm.createDirectory(at: to, withIntermediateDirectories: true)
            for item in items {
                let target = to.appendingPathComponent(item.lastPathComponent)
                if fm.fileExists(atPath: target.path) { problems.append(item.lastPathComponent + " (đã có ở thư mục mới)"); continue }
                do { try fm.moveItem(at: item, to: target) } catch { problems.append(item.lastPathComponent + ": " + error.localizedDescription) }
            }
            return problems.joined(separator: "; ")
        }.value
        relocating = false
        reload()
        storageNote = moved.isEmpty ? "Đã chuyển máy ảo sang: \(storageDisplayName)." : "Đã chuyển, trừ: \(moved)"
    }

    public func bundleURL(for vm: VirtualMachineConfig) -> URL {
        rootDirectory.appendingPathComponent(Self.safeName(vm.name) + ".3012vm", isDirectory: true)
    }

    public func diskURL(for vm: VirtualMachineConfig) -> URL { bundleURL(for: vm).appendingPathComponent("disk.img") }
    public func installerURL(for vm: VirtualMachineConfig) -> URL { bundleURL(for: vm).appendingPathComponent("installer.iso") }
    public func efiVarsURL(for vm: VirtualMachineConfig) -> URL { bundleURL(for: vm).appendingPathComponent("efi-vars.fd") }

    static func safeName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ."))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "VM" : String(cleaned.prefix(60))
    }

    // MARK: - Engine

    /// Each system emulator is a `qemu-<arch>-softmmu.framework`; Cityiscoding embeds the aarch64 one.
    public var engineStatus: EngineStatus { Self.detectedEngine }

    private static let detectedEngine: EngineStatus = {
        guard let frameworks = Bundle.main.privateFrameworksURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: frameworks.path) else { return .missing }
        let targets = names.compactMap { name -> String? in
            guard name.hasPrefix("qemu-"), name.hasSuffix("-softmmu.framework") else { return nil }
            return String(name.dropFirst("qemu-".count).dropLast("-softmmu.framework".count))
        }
        return targets.isEmpty ? .missing : .bundled(targets: targets.sorted())
    }()

    public func engineSupports(_ arch: VirtualMachineConfig.Architecture) -> Bool {
        if case .bundled(let targets) = engineStatus { return targets.contains(arch.rawValue) }
        return false
    }

    // MARK: - Primary VM (the terminal)

    public var primaryID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.primaryKey).flatMap(UUID.init(uuidString:)) }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: Self.primaryKey)
            rememberPrimaryName()
            objectWillChange.send()
        }
    }

    /// Read by the launch-time layout migration, which runs before this service exists.
    private func rememberPrimaryName() {
        if let name = primary?.name { UserDefaults.standard.set(name, forKey: "3012.vm.primaryName") }
    }

    public var primary: VirtualMachineConfig? {
        guard let id = primaryID else { return nil }
        return machines.first { $0.id == id }
    }

    /// The terminal VM has a system installed on its disk.
    public var primaryInstalled: Bool { primary?.installed == true }

    public var isPrimaryRunning: Bool { runningID != nil && runningID == primaryID && runState == .running }

    /// The Linux of the terminal VM (Alpine when none is set up yet).
    public var terminalDistro: LinuxDistro { primary?.linuxDistro ?? .alpine }

    public var runningMachine: VirtualMachineConfig? { machines.first { $0.id == runningID } }

    // MARK: - Device-aware defaults ("support more devices")

    /// Guest RAM that leaves room for iOS and the app itself (QEMU allocates guest RAM lazily).
    public static var recommendedMemoryMB: Int {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        let physicalDefault: Int
        switch gb {
        case 7.5...: physicalDefault = 2048
        case 5.5...: physicalDefault = 1536
        case 3.5...: physicalDefault = 1024
        default: physicalDefault = 768
        }
        let available = Int(os_proc_available_memory() / 1_048_576)
        guard available > 0 else { return max(512, min(physicalDefault, autoMemoryGrowthLimitMB)) }
        let budget = max(512, ((available - translationCacheMB - 384) / 256) * 256)
        // A new terminal VM starts at the size Auto RAM keeps in the background (1280 MiB on a 6 GB iPhone).
        return max(512, min(physicalDefault, budget, autoMemoryGrowthLimitMB))
    }

    /// Headroom left to the app itself (editor, SwiftUI, file cache, SSH) and iOS on top of the engine reserve.
    nonisolated static let autoMemoryHeadroomMB = 1024

    /// Guest RAM for an `autoMemory` terminal VM, in 256 MB steps, capped by the device maximum, never under the
    /// distro minimum; nil when the available memory is unknown. The configured size stays when it fits, grows only up
    /// to `backgroundSafeMB` (and what the app can spare above engine + headroom), shrinks to it when it is bigger,
    /// and to what fits when memory is short. Growing to everything free was a trap: file work (clone, installs) fills
    /// the guest's RAM with page cache, QEMU never gets those pages back, and iOS ends a background app that holds
    /// that much once the app on screen needs memory.
    nonisolated static func autoMemoryMB(current: Int, minimum: Int, availableMB: Int, reserveMB: Int,
                                         maximum: Int? = nil, physicalMB: Int? = nil) -> Int? {
        guard availableMB > 0 else { return nil }
        let cap = maximum ?? maximumMemoryMB
        let fit = ((availableMB - reserveMB - autoMemoryHeadroomMB) / 256) * 256
        let safe = backgroundSafeMB(physicalMB: physicalMB ?? physicalMemoryMB, reserveMB: reserveMB)
        // Never above the background-safe size, even when the configured size is bigger: 8.7.4 kept 1536 MiB on a
        // 6 GB iPhone whose limit is 1280 MiB (device log 2026-12-08), the size iOS ends first in the background.
        let target = current + reserveMB <= availableMB ? min(safe, max(current, min(fit, safe))) : min(fit, safe)
        return max(minimum, min(cap, target))
    }

    /// How far Auto RAM may grow: guest + engine reserve within 35 % of the iPhone's memory. Build 33 grew the guest
    /// to 2304 MiB on a 5636 MiB iPhone (with the 512 MiB reserve, half of it), and iOS ended the app soon after it
    /// went to the background. iOS sets no limit for background apps: a smaller footprint is only ended later.
    nonisolated static func backgroundSafeMB(physicalMB: Int, reserveMB: Int) -> Int {
        max(0, ((physicalMB * 35 / 100 - reserveMB) / 256) * 256)
    }

    nonisolated static var physicalMemoryMB: Int { Int(ProcessInfo.processInfo.physicalMemory / 1_048_576) }

    /// The most an Auto RAM terminal VM grows to on this iPhone (the terminal reserve is the one `preflight` uses).
    static var autoMemoryGrowthLimitMB: Int {
        backgroundSafeMB(physicalMB: physicalMemoryMB, reserveMB: translationCacheMB + 256)
    }

    nonisolated public static var maximumMemoryMB: Int {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return gb >= 7.5 ? 4096 : (gb >= 5.5 ? 3072 : (gb >= 3.5 ? 2048 : 1024))
    }

    /// Virtual size of a new disk. Sparse, so it only needs to be generous when the iPhone has room.
    public static func recommendedDiskGB(desktop: Bool) -> Int {
        let values = try? appDocuments.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let freeGB = Int((values?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_073_741_824)
        if desktop { return freeGB > 100 ? 64 : 40 }
        return freeGB > 64 ? 32 : 16
    }

    /// vCPUs: multi-threaded TCG maps one host thread per vCPU; keep cores free for the UI.
    public static var recommendedCPUCount: Int {
        min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 2))
    }

    /// Translation cache (MB): bigger is faster, but it counts against the app's memory limit.
    static var translationCacheMB: Int {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return gb >= 5.5 ? 256 : 128
    }

    // MARK: - Library

    public func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let bundles = (try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? []
        var found: [VirtualMachineConfig] = []
        for bundle in bundles where bundle.pathExtension == "3012vm" {
            guard let data = try? Data(contentsOf: bundle.appendingPathComponent("config.json")),
                  let config = try? JSONDecoder().decode(VirtualMachineConfig.self, from: data) else { continue }
            found.append(config)
        }
        machines = found.sorted { $0.createdAt > $1.createdAt }
    }

    func save(_ vm: VirtualMachineConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(vm).write(to: bundleURL(for: vm).appendingPathComponent("config.json"), options: .atomic)
        if let index = machines.firstIndex(where: { $0.id == vm.id }) {
            machines[index] = vm
        } else {
            reload()
        }
    }

    func update(_ vm: VirtualMachineConfig) {
        try? save(vm)
    }

    /// Creates the VM folder, a sparse disk of `diskSizeGB`, the UEFI vars store and copies the ISO in.
    @discardableResult
    public func create(name: String, architecture: VirtualMachineConfig.Architecture, memoryMB: Int, cpuCount: Int,
                       diskSizeGB: Int, iso: URL?, moveISO: Bool = false, distro: String = "alpine",
                       mode: VirtualMachineConfig.Mode = .terminal, desktopOS: DesktopVMProfile.GuestOS = .linux,
                       cloudImage: URL? = nil) async -> VirtualMachineConfig? {
        lastError = ""
        var vm = VirtualMachineConfig(id: UUID(), name: Self.safeName(name), architecture: architecture,
                                      memoryMB: memoryMB, cpuCount: cpuCount, diskSizeGB: diskSizeGB,
                                      hasInstaller: false, installerName: nil, createdAt: Date(),
                                      sshPort: nextSSHPort(), distro: distro, diskFormat: cloudImage == nil ? "raw" : "qcow2",
                                      mode: mode, desktopOS: desktopOS)
        let fm = FileManager.default
        // A leftover folder (an earlier failed attempt) must not block a new setup: pick the next free name.
        var suffix = 2
        let baseName = vm.name
        while fm.fileExists(atPath: bundleURL(for: vm).path) {
            vm.name = "\(baseName) \(suffix)"
            suffix += 1
        }
        retireRecoveredSystemFolder(named: vm.name)
        let bundle = bundleURL(for: vm)
        do {
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            busyMessage = "Đang tạo ổ đĩa \(diskSizeGB) GB…"
            try await makeDisk(for: vm, cloudImage: cloudImage)
            prepareEFIVars(for: vm)
            if let iso {
                busyMessage = "Đang chép ISO vào máy ảo…"
                let target = installerURL(for: vm)
                try await Task.detached(priority: .userInitiated) {
                    let scoped = iso.startAccessingSecurityScopedResource()
                    defer { if scoped { iso.stopAccessingSecurityScopedResource() } }
                    if moveISO {
                        try FileManager.default.moveItem(at: iso, to: target)
                    } else {
                        try FileManager.default.copyItem(at: iso, to: target)
                    }
                }.value
                vm.hasInstaller = true
                vm.installerName = iso.lastPathComponent
            }
            try save(vm)
            busyMessage = ""
            reload()
            return vm
        } catch {
            busyMessage = ""
            lastError = "Không tạo được máy ảo: \(error.localizedDescription)"
            try? fm.removeItem(at: bundle)
            return nil
        }
    }

    /// System folders set aside for an old VM of this name must not be restored into a fresh system: keep them,
    /// under another name.
    private func retireRecoveredSystemFolder(named name: String) {
        let folder = linuxHomeDirectory.appendingPathComponent(LinuxStorageLayout.recoveredFolderName, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        guard LinuxStorageLayout.exists(folder) else { return }
        LinuxStorageLayout.moveKeepingBoth(folder, to: folder.deletingLastPathComponent().appendingPathComponent(name + " - cũ"))
    }

    /// A free host port for this VM's SSH forward, so two VMs never share one.
    private func nextSSHPort() -> Int {
        let used = Set(machines.map { $0.sshPort })
        return (22022...22122).first { !used.contains($0) } ?? 22022
    }

    /// The VM's disk: a fresh sparse raw file, or a copy of a cloud image (grown on its first boot). Cloud images
    /// also get the cloud-init seed folder.
    private func makeDisk(for vm: VirtualMachineConfig, cloudImage: URL?) async throws {
        let disk = diskURL(for: vm)
        let bytes = UInt64(max(1, vm.diskSizeGB)) * 1_073_741_824
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try? fm.removeItem(at: disk)
            if let cloudImage {
                try fm.copyItem(at: cloudImage, to: disk)
                return
            }
            // A sparse file: APFS only allocates the blocks the guest actually writes.
            guard fm.createFile(atPath: disk.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let handle = try FileHandle(forWritingTo: disk)
            defer { try? handle.close() }
            try handle.truncate(atOffset: bytes)
        }.value
        let seed = seedDirectory(for: vm)
        try? FileManager.default.removeItem(at: seed)
        // Only cloud-init reads the seed disk.
        guard cloudImage != nil, vm.linuxDistro.kind == .cloudImage else { return }
        let family = vm.linuxDistro.family
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        try CloudSeed.metaData(instanceID: vm.id.uuidString)
            .write(to: seed.appendingPathComponent("meta-data"), atomically: true, encoding: .utf8)
        try CloudSeed.userData(publicKey: VMGuestSSH.shared.publicKeyLine, family: family)
            .write(to: seed.appendingPathComponent("user-data"), atomically: true, encoding: .utf8)
    }

    public func seedDirectory(for vm: VirtualMachineConfig) -> URL {
        bundleURL(for: vm).appendingPathComponent("seed", isDirectory: true)
    }

    /// Renames a stopped VM (its bundle folder follows).
    @discardableResult
    public func rename(_ vm: VirtualMachineConfig, to newName: String) -> Bool {
        let clean = Self.safeName(newName)
        guard clean != vm.name else { return true }
        guard runningID != vm.id else {
            lastError = "Hãy tắt máy ảo trước khi đổi tên."
            return false
        }
        var updated = vm
        updated.name = clean
        let from = bundleURL(for: vm)
        let to = bundleURL(for: updated)
        guard !FileManager.default.fileExists(atPath: to.path) else {
            lastError = "Đã có máy ảo tên “\(clean)”."
            return false
        }
        do {
            try FileManager.default.moveItem(at: from, to: to)
            try save(updated)
        } catch {
            lastError = "Không đổi tên được: \(error.localizedDescription)"
            reload()
            return false
        }
        reload()
        if primaryID == updated.id { rememberPrimaryName() }
        return true
    }

    /// Runs the first-run setup again on an existing VM: new settings, a fresh disk and the chosen ISO or cloud
    /// image (also switches distribution). The shared home and projects are not touched.
    public func prepareForReinstall(_ vm: VirtualMachineConfig, memoryMB: Int, cpuCount: Int, diskSizeGB: Int,
                                    iso: URL?, distro: String? = nil, cloudImage: URL? = nil) async -> VirtualMachineConfig? {
        lastError = ""
        guard !runState.isActive else {
            lastError = "Hãy tắt máy ảo trước khi cài lại."
            return nil
        }
        retireRecoveredSystemFolder(named: vm.name)
        var updated = vm
        updated.memoryMB = memoryMB
        updated.cpuCount = cpuCount
        updated.diskSizeGB = diskSizeGB
        updated.installed = false
        if let distro { updated.distro = distro }
        updated.diskFormat = cloudImage == nil ? "raw" : "qcow2"
        let installer = installerURL(for: vm)
        do {
            busyMessage = "Đang làm mới ổ đĩa \(diskSizeGB) GB…"
            if updated.linuxDistro.usesDiskImage, updated.mode == .terminal {
                guard cloudImage != nil else {
                    busyMessage = ""
                    lastError = "Chưa tải ảnh đĩa của \(updated.linuxDistro.name)."
                    return nil
                }
                try? FileManager.default.removeItem(at: installer)
                updated.hasInstaller = false
                updated.installerName = nil
            } else if let iso, iso.standardizedFileURL.path != installer.standardizedFileURL.path {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let scoped = iso.startAccessingSecurityScopedResource()
                    defer { if scoped { iso.stopAccessingSecurityScopedResource() } }
                    try? fm.removeItem(at: installer)
                    try fm.copyItem(at: iso, to: installer)
                }.value
                updated.hasInstaller = true
                updated.installerName = iso.lastPathComponent
            }
            try await makeDisk(for: updated, cloudImage: cloudImage)
            // A fresh NVRAM too, so a boot entry from the previous system cannot win over the new one.
            try? FileManager.default.removeItem(at: efiVarsURL(for: vm))
            prepareEFIVars(for: updated)
            if !updated.linuxDistro.usesDiskImage || updated.mode == .desktop {
                guard updated.hasInstaller, FileManager.default.fileExists(atPath: installer.path) else {
                    busyMessage = ""
                    lastError = "Chưa có ISO cho máy ảo. Hãy tải Alpine hoặc chọn file ISO."
                    return nil
                }
            }
            try save(updated)
            reload()
            busyMessage = ""
            return updated
        } catch {
            busyMessage = ""
            lastError = "Không chuẩn bị được máy ảo: \(error.localizedDescription)"
            return nil
        }
    }

    /// UEFI firmware and its variable-store template. Graphical VMs use the bundled EDK2 build with a ramfb driver
    /// (Windows draws nothing with the terminal firmware).
    private func firmware(for vm: VirtualMachineConfig) -> (code: URL, vars: URL)? {
        guard let data = QEMUEngine.dataDirectory else { return nil }
        if vm.mode == .desktop {
            let code = data.appendingPathComponent("edk2-desktop-code.fd")
            if FileManager.default.fileExists(atPath: code.path) {
                return (code, data.appendingPathComponent("edk2-desktop-vars.fd"))
            }
        }
        return (data.appendingPathComponent("edk2-aarch64-code.fd"), data.appendingPathComponent("edk2-arm-vars.fd"))
    }

    private func prepareEFIVars(for vm: VirtualMachineConfig) {
        let target = efiVarsURL(for: vm)
        guard !FileManager.default.fileExists(atPath: target.path), let found = firmware(for: vm) else { return }
        let code = found.code
        let template = found.vars
        guard FileManager.default.fileExists(atPath: template.path),
              (try? FileManager.default.copyItem(at: template, to: target)) != nil else { return }
        // pflash wants the variable store as large as the firmware (64 MiB): pad the template with zeros, so boot
        // entries written by installers survive reboots.
        if let size = (try? FileManager.default.attributesOfItem(atPath: code.path))?[.size] as? NSNumber,
           let handle = try? FileHandle(forWritingTo: target) {
            try? handle.truncate(atOffset: size.uint64Value)
            try? handle.close()
        }
    }

    public func removeInstaller(_ vm: VirtualMachineConfig) {
        try? FileManager.default.removeItem(at: installerURL(for: vm))
        var updated = vm
        updated.hasInstaller = false
        updated.installerName = nil
        try? save(updated)
        reload()
    }

    public func delete(_ vm: VirtualMachineConfig) {
        guard runningID != vm.id else {
            lastError = "Hãy tắt máy ảo trước khi xoá."
            return
        }
        try? FileManager.default.removeItem(at: bundleURL(for: vm))
        if primaryID == vm.id { primaryID = nil }
        reload()
    }

    /// Space the disk image really uses on the iPhone (sparse) vs. its virtual size.
    public func diskUsage(_ vm: VirtualMachineConfig) -> (allocated: Int64, virtual: Int64) {
        let url = diskURL(for: vm)
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        // A qcow2 file is smaller than the disk it describes.
        let virtual = vm.diskFormat == "qcow2" ? Int64(vm.diskSizeGB) * 1_073_741_824 : Int64(values?.fileSize ?? 0)
        return (Int64(values?.totalFileAllocatedSize ?? 0), virtual)
    }

    // MARK: - Alpine ISO download

    /// Verified Alpine ISOs are kept here (Files → Cityiscoding → VMs → ISO) and reused instead of downloading again.
    public var isoCacheDirectory: URL { rootDirectory.appendingPathComponent("ISO", isDirectory: true) }

    /// The newest verified Alpine virt ISO already downloaded, if any.
    public func cachedAlpineISO() -> URL? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: isoCacheDirectory.path) else { return nil }
        let isos = names.filter { $0.hasPrefix("alpine-virt-") && $0.hasSuffix("-aarch64.iso") }
            .filter { fm.fileExists(atPath: isoCacheDirectory.appendingPathComponent($0 + ".sha256").path) }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        return isos.last.map { isoCacheDirectory.appendingPathComponent($0) }
    }

    /// SHA-256 or SHA-512 of `url`, matching the length of the expected hex digest.
    nonisolated private static func fileDigest(of url: URL, like expected: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let long = expected.count == 128
        var sha256 = SHA256()
        var sha512 = SHA512()
        while true {
            let chunk = handle.readData(ofLength: 4 * 1024 * 1024)
            if chunk.isEmpty { break }
            if long { sha512.update(data: chunk) } else { sha256.update(data: chunk) }
        }
        let bytes: [UInt8] = long ? Array(sha512.finalize()) : Array(sha256.finalize())
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether `file` in the cache is the verified copy of `sha` (sidecar written after a successful check, plus the
    /// size it had then; a mismatch falls back to hashing the file again).
    private func cachedCopyMatches(_ file: URL, sha: String) async -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return false }
        let sidecar = file.appendingPathExtension("sha256")
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        if let saved = try? String(contentsOf: sidecar, encoding: .utf8) {
            let parts = saved.split(separator: " ").map(String.init)
            if parts.count == 2, parts[0] == sha.lowercased(), Int(parts[1]) == size { return true }
        }
        let expected = sha.lowercased()
        let digest = try? await Task.detached(priority: .userInitiated) { try Self.fileDigest(of: file, like: expected) }.value
        guard digest == expected else { return false }
        try? "\(sha.lowercased()) \(size)".write(to: sidecar, atomically: true, encoding: .utf8)
        return true
    }

    /// Returns the current Alpine "virt" ISO for aarch64: the verified copy already downloaded when it is still the
    /// latest release, otherwise a fresh download from the official CDN checked against `latest-releases.yaml`.
    /// Offline, the newest verified copy is used. The file stays in `isoCacheDirectory`.
    public func downloadAlpineISO(progress: @escaping (String) -> Void) async throws -> URL {
        let base = URL(string: "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/")!
        let fm = FileManager.default
        try? fm.createDirectory(at: isoCacheDirectory, withIntermediateDirectories: true)
        progress("Đang lấy danh sách bản phát hành Alpine…")
        let entry: (file: String, sha256: String)
        do {
            var request = URLRequest(url: base.appendingPathComponent("latest-releases.yaml"))
            request.timeoutInterval = 20
            let (yamlData, _) = try await URLSession.shared.data(for: request)
            guard let parsed = Self.parseAlpineRelease(String(decoding: yamlData, as: UTF8.self), flavor: "alpine-virt") else {
                throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không đọc được latest-releases.yaml của Alpine."])
            }
            entry = parsed
        } catch {
            if let cached = cachedAlpineISO() {
                progress("Không kết nối được máy chủ Alpine — dùng bản đã tải \(cached.lastPathComponent).")
                return cached
            }
            throw error
        }
        let target = try await fetchVerified(entry.file, from: base, digest: entry.sha256, progress: progress)
        // Keep only the newest release.
        for name in (try? fm.contentsOfDirectory(atPath: isoCacheDirectory.path)) ?? []
        where name.hasPrefix("alpine-virt-") && !name.hasPrefix(entry.file) {
            try? fm.removeItem(at: isoCacheDirectory.appendingPathComponent(name))
        }
        return target
    }

    /// `file` from `base` in the cache: reused when it matches `digest`, otherwise downloaded and verified.
    private func fetchVerified(_ file: String, from base: URL, digest: String, saveAs: String? = nil,
                               progress: @escaping (String) -> Void) async throws -> URL {
        let fm = FileManager.default
        let local = saveAs ?? file
        try? fm.createDirectory(at: isoCacheDirectory, withIntermediateDirectories: true)
        let expected = digest.lowercased()
        let target = isoCacheDirectory.appendingPathComponent(local)
        if fm.fileExists(atPath: target.path) {
            progress("Đã có \(file), đang kiểm tra…")
            if await cachedCopyMatches(target, sha: expected) {
                progress("Dùng lại \(file) đã tải trước đó (mã kiểm tra khớp).")
                return target
            }
            try? fm.removeItem(at: target)
            try? fm.removeItem(at: target.appendingPathExtension("sha256"))
        }
        progress("Đang tải \(file)…")
        let partial = isoCacheDirectory.appendingPathComponent(local + ".part")
        var outcome = try await segmentedDownload(file, from: base.appendingPathComponent(file), into: partial,
                                                  expected: expected, progress: progress)
        if outcome.digest != expected, outcome.resumedBytes > 0 {
            // Pieces from an earlier run did not belong to this file after all: once more from nothing.
            AppDiagnosticLog.shared.record("download", "\(file): checksum mismatch after resuming, downloading again", level: "warning")
            SegmentedDownloader(source: base, partial: partial, makeDigest: { CryptoStreamingDigest(long: false) }, onProgress: { _ in }).discard()
            outcome = try await segmentedDownload(file, from: base.appendingPathComponent(file), into: partial,
                                                  expected: expected, progress: progress)
        }
        let actual = outcome.digest
        guard actual == expected else {
            try? fm.removeItem(at: partial)
            try? fm.removeItem(at: partial.appendingPathExtension("state"))
            throw NSError(domain: "VM", code: 11, userInfo: [NSLocalizedDescriptionKey: "File tải về sai mã kiểm tra, đã xoá."])
        }
        try fm.moveItem(at: partial, to: target)
        let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        try? "\(actual) \(size)".write(to: target.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
        return target
    }

    /// One download through `SegmentedDownloader`: 8 connections, which keep going while iOS lets the app run in the
    /// background; iOS's background transfer takes the pieces only when that time runs out (`BackgroundDownloadWindow`),
    /// and they come back on willEnterForeground. Checksum computed as it arrives.
    private func segmentedDownload(_ file: String, from url: URL, into partial: URL, expected: String,
                                   progress: @escaping (String) -> Void) async throws -> SegmentedDownloader.Outcome {
        let long = expected.count == 128
        let downloader = SegmentedDownloader(
            source: url, partial: partial, handoff: BackgroundPieceService.shared,
            makeDigest: { CryptoStreamingDigest(long: long) },
            onProgress: { p in
                let mb = Double(p.received) / 1_048_576
                var text: String
                if p.total > 0 {
                    text = String(format: "Đang tải %@… %.0f%% (%.0f/%.0f MB)", file, Double(p.received) * 100 / Double(p.total),
                                  mb, Double(p.total) / 1_048_576)
                } else {
                    text = String(format: "Đang tải %@… %.0f MB", file, mb)
                }
                if p.bytesPerSecond > 0 {
                    text += String(format: " · %.1f MB/s · %d kết nối", p.bytesPerSecond / 1_048_576, p.connections)
                    if p.total > p.received {
                        let left = Double(p.total - p.received) / p.bytesPerSecond
                        text += left < 90 ? String(format: " · còn ~%.0f s", left) : String(format: " · còn ~%.0f phút", left / 60)
                    }
                }
                let line = text
                DispatchQueue.main.async { progress(line) }
            })
        let center = NotificationCenter.default
        let away = BackgroundDownloadWindow(downloader: downloader)
        let leaving = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { away.begin() }
        }
        let returning = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { away.end() }
        }
        defer {
            center.removeObserver(leaving)
            center.removeObserver(returning)
            away.end()
        }
        // Started in the background (a woken setup): the pieces go to the background transfer at once.
        if UIApplication.shared.applicationState == .background {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                Self.handOffInBackground(downloader)
            }
        }
        let outcome = try await downloader.run()
        AppDiagnosticLog.shared.record("download", String(
            format: "%@: %.1f MB in %.1f s (%.1f MB/s), %d connection(s)%@%@, from %@",
            file, Double(outcome.bytes) / 1_048_576, outcome.seconds,
            Double(outcome.bytes - outcome.resumedBytes) / 1_048_576 / max(outcome.seconds, 0.001), outcome.connections,
            outcome.segmented ? "" : " (server without ranges)",
            outcome.resumedBytes > 0 ? String(format: ", %.1f MB resumed", Double(outcome.resumedBytes) / 1_048_576) : "",
            outcome.finalURL.host ?? "?"))
        return outcome
    }

    /// The app left the screen during a download. Until 8.6.7 every piece went to iOS's background transfer at once:
    /// each in-flight range was cancelled and restarted from its first byte by a transfer iOS paces (much slower on
    /// cellular), and taken back the same way on return, so every trip to another app or the PiP window threw away
    /// up to 8 ranges of progress (the download slowed down the longer it ran). Now the connections keep going under
    /// a UIKit background task, and the hand-off happens only in its expiration handler, when iOS is about to suspend
    /// the app; with the terminal keep-alive playing, the app keeps running and the connections with it.
    @MainActor
    private final class BackgroundDownloadWindow {
        private let downloader: SegmentedDownloader
        private var task: UIBackgroundTaskIdentifier = .invalid
        private var handedOff = false

        init(downloader: SegmentedDownloader) { self.downloader = downloader }

        func begin() {
            guard task == .invalid else { return }
            task = UIApplication.shared.beginBackgroundTask(withName: "3012.download") { [weak self] in
                MainActor.assumeIsolated { self?.expire() }
            }
            AppDiagnosticLog.shared.record("download", "app in the background: connections keep going"
                + String(format: " (%.0f s granted)", min(UIApplication.shared.backgroundTimeRemaining, 9999)))
            // No background time at all: hand off now.
            if task == .invalid { expire() }
        }

        /// Back on screen (or the download is over): the connections take back whatever the background transfer has.
        func end() {
            if handedOff {
                handedOff = false
                downloader.enterForeground()
            }
            finishTask()
        }

        private func expire() {
            if !handedOff {
                handedOff = true
                AppDiagnosticLog.shared.record("download", "background time over: pieces handed to iOS's background transfer")
                // Well under a second (cancel requests, create background tasks); still inside the expiring task.
                downloader.enterBackground()
            }
            finishTask()
        }

        private func finishTask() {
            if task != .invalid {
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
        }
    }

    /// A few seconds of runtime (a UIKit background task) to stop the connections and hand the pieces to iOS's
    /// background transfer; it needs well under a second.
    private static func handOffInBackground(_ downloader: SegmentedDownloader) {
        let task = UIApplication.shared.beginBackgroundTask(withName: "3012.download.handoff", expirationHandler: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            downloader.enterBackground()
            DispatchQueue.main.async {
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        }
    }

    private func checksumList(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không tải được danh sách mã kiểm tra."])
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The verified cloud image of `distro` already downloaded, if any.
    public func cachedCloudImage(_ distro: LinuxDistro) -> URL? {
        let fm = FileManager.default
        var name = distro.fileName
        if let pattern = distro.filePattern {
            let names = (try? fm.contentsOfDirectory(atPath: isoCacheDirectory.path)) ?? []
            name = names.filter { $0.range(of: "^" + pattern + "$", options: .regularExpression) != nil }
                .max(by: LinuxDistro.isOlder) ?? ""
        }
        let file = isoCacheDirectory.appendingPathComponent(name)
        guard !name.isEmpty, distro.usesDiskImage, fm.fileExists(atPath: file.path),
              fm.fileExists(atPath: file.appendingPathExtension("sha256").path) else { return nil }
        return file
    }

    /// Downloads (or reuses) the official arm64 cloud image of `distro`, verified against its checksum list.
    public func downloadCloudImage(_ distro: LinuxDistro, progress: @escaping (String) -> Void) async throws -> URL {
        guard let base = URL(string: distro.baseURL) else {
            throw NSError(domain: "VM", code: 12, userInfo: [NSLocalizedDescriptionKey: "Địa chỉ tải không hợp lệ."])
        }
        progress("Đang lấy mã kiểm tra của \(distro.name)…")
        let file: String
        let digest: String
        do {
            if let pattern = distro.filePattern {
                guard let newest = LinuxDistro.newestFile(matching: pattern, inIndex: try await checksumList(base)) else {
                    throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy ảnh đĩa trên máy chủ."])
                }
                file = newest
                // `<file>.sha512` holds the bare digest.
                let text = try await checksumList(base.appendingPathComponent(newest + ".sha512"))
                let found = text.split(whereSeparator: { $0.isWhitespace }).first.map { $0.lowercased() } ?? ""
                guard found.count == 128, found.allSatisfy({ $0.isHexDigit }) else {
                    throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Mã kiểm tra của \(newest) không hợp lệ."])
                }
                digest = found
            } else {
                file = distro.fileName
                guard let list = URL(string: distro.checksumURL),
                      let found = LinuxDistro.digest(of: file, inList: try await checksumList(list)) else {
                    throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không thấy \(file) trong danh sách mã kiểm tra."])
                }
                digest = found
            }
        } catch {
            if let cached = cachedCloudImage(distro) {
                progress("Không kết nối được máy chủ — dùng ảnh đã tải \(cached.lastPathComponent).")
                return cached
            }
            throw error
        }
        return try await fetchVerified(file, from: base, digest: digest, progress: progress)
    }

    /// The Debian netboot ISO (`LinuxDistro.debianNetboot`), verified against the installer's checksum list.
    public func downloadDebianNetbootISO(progress: @escaping (String) -> Void) async throws -> URL {
        let distro = LinuxDistro.debianNetboot
        guard let base = URL(string: distro.baseURL), let list = URL(string: distro.checksumURL) else {
            throw NSError(domain: "VM", code: 12, userInfo: [NSLocalizedDescriptionKey: "Địa chỉ tải không hợp lệ."])
        }
        progress("Đang lấy mã kiểm tra của bộ cài mạng Debian…")
        guard let digest = LinuxDistro.digest(of: distro.fileName, inList: try await checksumList(list)) else {
            throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không thấy mini.iso trong danh sách mã kiểm tra."])
        }
        return try await fetchVerified(distro.fileName, from: base, digest: digest,
                                       saveAs: "debian-trixie-arm64-netboot.iso", progress: progress)
    }

    /// The current Alpine "standard" ISO for aarch64 (the lightest base for a graphical desktop: `setup-desktop`).
    public func downloadAlpineStandardISO(progress: @escaping (String) -> Void) async throws -> URL {
        let base = URL(string: "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/")!
        progress("Đang lấy bản Alpine standard mới nhất…")
        let yaml = try await checksumList(base.appendingPathComponent("latest-releases.yaml"))
        guard let entry = Self.parseAlpineRelease(yaml, flavor: "alpine-standard") else {
            throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không đọc được latest-releases.yaml của Alpine."])
        }
        return try await fetchVerified(entry.file, from: base, digest: entry.sha256, progress: progress)
    }

    /// The current Debian arm64 network installer (a small ISO that can install a graphical desktop).
    public func downloadDebianNetinstISO(progress: @escaping (String) -> Void) async throws -> URL {
        let base = URL(string: "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/")!
        progress("Đang lấy bản cài Debian arm64 mới nhất…")
        let list = try await checksumList(base.appendingPathComponent("SHA256SUMS"))
        let names = list.split(whereSeparator: \.isNewline).compactMap { $0.split(separator: " ").last.map(String.init) }
        guard let file = names.first(where: { $0.hasPrefix("debian-") && $0.hasSuffix("-arm64-netinst.iso") }),
              let digest = LinuxDistro.digest(of: file, inList: list) else {
            throw NSError(domain: "VM", code: 10, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy bản netinst trên máy chủ Debian."])
        }
        return try await fetchVerified(file, from: base, digest: digest, progress: progress)
    }

    /// Picks `file:` and `sha256:` of the given flavor from Alpine's latest-releases.yaml.
    nonisolated static func parseAlpineRelease(_ yaml: String, flavor: String) -> (file: String, sha256: String)? {
        var currentFlavor = ""
        var file = ""
        var sha = ""
        func flush() -> (String, String)? {
            (currentFlavor == flavor && file.hasSuffix(".iso") && !sha.isEmpty) ? (file, sha) : nil
        }
        for raw in yaml.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-") {
                if let done = flush() { return done }
                currentFlavor = ""; file = ""; sha = ""
            }
            let body = line.hasPrefix("-") ? String(line.dropFirst()).trimmingCharacters(in: .whitespaces) : line
            if body.hasPrefix("flavor:") { currentFlavor = body.dropFirst("flavor:".count).trimmingCharacters(in: .whitespaces) }
            if body.hasPrefix("file:") { file = body.dropFirst("file:".count).trimmingCharacters(in: .whitespaces) }
            if body.hasPrefix("sha256:") { sha = body.dropFirst("sha256:".count).trimmingCharacters(in: .whitespaces) }
        }
        return flush()
    }

    // MARK: - QEMU command line

    /// Unix sockets have a ~104 byte path limit; only one VM runs at a time, so short fixed names in tmp are enough.
    public func socketPath(kind: String) -> String {
        (FileManager.default.temporaryDirectory.path as NSString).appendingPathComponent("vm\(kind).sock")
    }

    private static func escape(_ value: String) -> String { value.replacingOccurrences(of: ",", with: ",,") }

    /// Host folders shared with the guest over virtio-9p (mount tag → host folder): /documents and
    /// /opt/3012-ext (extensions + their Node host). Projects have no share of their own any more: they are
    /// folders of the Linux home (/root), see `sharedFolders(for:)`.
    public var sharedFolders: [(tag: String, url: URL)] {
        let fm = FileManager.default
        try? fm.createDirectory(at: ExtensionPaths.root, withIntermediateDirectories: true)
        return [("documents", fm.urls(for: .documentDirectory, in: .userDomainMask)[0]),
                ("ext3012", ExtensionPaths.root)]
    }

    /// The common shares plus the guest's home folder (`home3012` → /root) when it lives on the iPhone.
    /// /etc, /opt and /var are deliberately not live shares: iOS files cannot carry Linux ownership (sshd then refuses
    /// to start) and a share on /opt hid /opt/3012-ext, which could not be mounted a second time. They are copied to
    /// the iPhone one way instead (`GuestScripts.systemMirror`).
    public func sharedFolders(for vm: VirtualMachineConfig) -> [(tag: String, url: URL)] {
        var list = sharedFolders
        let documents = Self.appDocuments
        for (tag, folder) in [("home3012", linuxHomeDirectory),
                              ("syshome3012", LinuxStorageLayout.systemHome(in: documents)),
                              ("www3012", LinuxStorageLayout.www(in: documents)),
                              ("srv3012", LinuxStorageLayout.srv(in: documents))] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            list.append((tag, folder))
        }
        return list
    }

    /// The arguments for QEMU (headless: serial console → terminal, QMP for control, SSH forwarded to localhost).
    /// Tuned for TCG on iPhone: aarch64 guest on the arm64 host, a Cortex-A72 CPU model (no pointer-auth / SVE
    /// emulation, which are slow in TCG), multi-threaded TCG, virtio everywhere, and a write-back disk cache whose
    /// flushes the guest controls (the data is on the disk image, not in RAM).
    public func qemuArguments(_ vm: VirtualMachineConfig, bootInstaller: Bool, jitFromDebugger: Bool, shares: Bool, interpreter: Bool = false) -> [String] {
        let disk = Self.escape(diskURL(for: vm).path)
        let desktop = vm.mode == .desktop
        var args: [String] = ["qemu-system-\(vm.architecture.rawValue)", "-name", "Cityiscoding"]
        if let data = QEMUEngine.dataDirectory { args += ["-L", data.path] }
        // TXM: StikDebug prepares the whole RX alias of the code buffer page by page; keep it moderate.
        var tbSize = JITStatusService.shared.usesScript && jitFromDebugger ? min(128, Self.translationCacheMB) : Self.translationCacheMB
        if UserDefaults.standard.bool(forKey: Self.reducedTBKey) { tbSize = min(tbSize, 64) }
        var accel = "tcg,thread=multi,tb-size=\(tbSize)"
        // Debugger-granted JIT has no MAP_JIT RWX pages: QEMU maps the code buffer twice (RW + RX).
        // The interpreter build keeps translated code in plain memory (no executable pages at all).
        if jitFromDebugger && !interpreter { accel += ",split-wx=on" }
        switch vm.architecture {
        case .aarch64:
            // Terminal VMs: ARMv8.2 (atomics). Current arm64 builds of tools such as Claude Code are reported to crash
            // on the ARMv8.0 Cortex-A72.
            args += ["-machine", "virt,gic-version=3", "-cpu", desktop ? DesktopVMProfile.cpuModel(vm.desktopOS) : "cortex-a76"]
            if let code = firmware(for: vm)?.code.path {
                if FileManager.default.fileExists(atPath: efiVarsURL(for: vm).path) {
                    args += ["-drive", "if=pflash,format=raw,unit=0,file=\(Self.escape(code)),readonly=on",
                             "-drive", "if=pflash,format=raw,unit=1,file=\(Self.escape(efiVarsURL(for: vm).path))"]
                } else {
                    args += ["-bios", code]
                }
            }
        case .x86_64:
            args += ["-machine", "q35,vmport=off,hpet=off", "-cpu", "max"]
        }
        args += ["-accel", accel,
                 "-smp", "\(max(1, vm.cpuCount))", "-m", "\(max(256, vm.memoryMB))",
                 "-rtc", "base=\(desktop && vm.desktopOS == .windows ? "localtime" : "utc")",
                 "-device", "virtio-rng-pci"]
        if desktop {
            let iso = bootInstaller && vm.hasInstaller ? installerURL(for: vm).path : nil
            args += DesktopVMProfile.arguments(os: vm.desktopOS, disk: diskURL(for: vm).path, diskFormat: vm.diskFormat,
                                               installerISO: iso, vncSocket: socketPath(kind: "v"))
            if shares && vm.desktopOS == .linux { args += shareArguments(vm) }
        } else {
            // During the first install the guest's flushes are ignored (cache=unsafe): setup-alpine, mkfs and apk
            // flush constantly and each flush costs a full round trip through the emulator. A failed install is
            // simply redone. The installed system keeps this mode until the app is next opened (the install ends
            // with a reset of the same QEMU); its writes still reach the host's page cache, so they survive the app
            // being closed. Every later start runs with write-back + real flushes.
            args += ["-drive", "if=none,id=hd0,file=\(disk),format=\(vm.diskFormat),cache=\(bootInstaller && vm.hasInstaller ? "unsafe" : "writeback"),aio=threads,discard=unmap,detect-zeroes=unmap",
                     "-device", "virtio-blk-pci,drive=hd0,bootindex=1"]
            if bootInstaller && vm.hasInstaller {
                args += ["-device", "virtio-scsi-pci,id=scsi0",
                         "-drive", "if=none,id=cd0,file=\(Self.escape(installerURL(for: vm).path)),format=raw,media=cdrom,readonly=on",
                         "-device", "scsi-cd,bus=scsi0.0,drive=cd0,bootindex=0,id=\(DesktopVMProfile.installerDeviceID)"]
            }
            if vm.needsCloudSeed {
                args += ["-drive", "if=none,id=seed,driver=vvfat,dir=\(Self.escape(seedDirectory(for: vm).path)),label=cidata,read-only=on",
                         "-device", "virtio-blk-pci,drive=seed"]
            }
            args += ["-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(vm.sshPort)-:22",
                     "-device", "virtio-net-pci,netdev=net0,romfile="]
            if shares { args += shareArguments(vm) }
        }
        args += ["-display", "none", "-monitor", "none",
                 "-chardev", "socket,id=con0,path=\(Self.escape(socketPath(kind: "s"))),server=on,wait=off",
                 "-serial", "chardev:con0",
                 "-qmp", "unix:\(Self.escape(socketPath(kind: "q"))),server=on,wait=off"]
        return args
    }

    private func shareArguments(_ vm: VirtualMachineConfig) -> [String] {
        sharedFolders(for: vm).enumerated().flatMap { index, share in
            ["-fsdev", "local,id=fs\(index),path=\(Self.escape(share.url.path)),security_model=none",
             "-device", "virtio-9p-pci,fsdev=fs\(index),mount_tag=\(share.tag)"]
        }
    }

    public func commandLine(_ vm: VirtualMachineConfig, jit: Bool) -> String {
        qemuArguments(vm, bootInstaller: !vm.installed, jitFromDebugger: jit, shares: true).map { arg in
            arg.contains(" ") ? "'\(arg)'" : arg
        }.joined(separator: " ")
    }

    // MARK: - Run

    /// Starts `vm` in this process. Throws when the engine is missing, JIT cannot be made ready, a file is missing or
    /// another VM runs. Safe against double taps: a second call while one is starting throws instead of racing.
    public func start(_ vm: VirtualMachineConfig, bootInstaller: Bool) async throws {
        func failure(_ code: Int, _ message: String) -> NSError {
            NSError(domain: "VM", code: code, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard !runState.isActive else {
            if runningID == vm.id { return }
            throw failure(1, "Một máy ảo khác đang chạy.")
        }
        guard !startInFlight else { throw failure(1, "Máy ảo đang được khởi động.") }
        guard engineSupports(vm.architecture) else {
            throw failure(2, "Bản build này không kèm engine QEMU cho \(vm.architecture.title).")
        }
        if QEMUEngine.shared.requiresRelaunch {
            throw failure(4, "QEMU đã kết thúc trong phiên này. Hãy đóng hẳn Cityiscoding (vuốt khỏi đa nhiệm) rồi mở lại.")
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: diskURL(for: vm).path) else {
            throw failure(5, "Thiếu ổ đĩa disk.img của “\(vm.name)”.")
        }
        if bootInstaller, vm.hasInstaller, !fm.fileExists(atPath: installerURL(for: vm).path) {
            throw failure(6, "Thiếu file ISO của “\(vm.name)”. Hãy chọn lại ISO.")
        }
        startInFlight = true
        defer { startInFlight = false }
        lastError = ""
        startupFailure = nil
        lastExitDetail = ""
        // Everything QEMU would reject with exit() (which costs an app restart) is checked and fixed first.
        let vm = try preflight(vm)
        let jit = JITStatusService.shared
        var interpreter = plannedInterpreter(for: vm.architecture)
        let jitFailedAt = UserDefaults.standard.double(forKey: Self.jitFailedKey)
        if interpreter, cpuMode == .automatic, jit.activeEnabler != nil, !jit.isEnabled, !jitCrashedRecently, jitFailedAt > 0 {
            // Chosen without asking StikDebug (a JIT failure in the last 12 h): the setup screen showed nothing about it
            // until 8.7.10, so a resumed first boot looked like a normal, just slower, start. A plain stop and start
            // asks nothing either: only "Chuyển sang JIT" forgets the failure and relaunches through StikDebug.
            let when = Date(timeIntervalSince1970: jitFailedAt).formatted(date: .omitted, time: .shortened)
            lastExitDetail = "Máy ảo chạy không JIT (chậm hơn) vì lần bật JIT lúc \(when) thất bại. Để dùng JIT: bấm «Chuyển sang JIT» "
                + "ở thanh vàng trong tab Terminal (trên 4G/5G bật chế độ máy bay trước, tắt lại khi máy ảo đã chạy)."
            AppDiagnosticLog.shared.record("vm", "starting without JIT: the JIT attempt at \(when) failed, StikDebug not asked")
        }
        if !interpreter {
            busyMessage = "Đang chuẩn bị JIT…"
            // If JIT needs a new launch (iOS 26), the new process carries on with this start.
            jit.resumeAfterRelaunch = VMOpenRequest(target: vm.id,
                                                    action: bootInstaller ? .install : (vm.mode == .desktop ? .desktop : .terminal))
            if let problem = await jit.prepareForQEMU(status: { [weak self] note in self?.busyMessage = note }) {
                // Automatic mode: no JIT now → run the same VM with the interpreter instead of failing.
                if cpuMode == .automatic, interpreterAvailable(vm.architecture), !Task.isCancelled {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.jitFailedKey)
                    lastExitDetail = "Máy ảo đang chạy không JIT (chậm hơn). Lý do: \(problem)"
                    interpreter = true
                } else {
                    busyMessage = ""
                    throw failure(3, problem)
                }
            } else {
                UserDefaults.standard.removeObject(forKey: Self.jitFailedKey)
            }
        }
        // Cityiscoding's script stays attached until QEMU's brk #0x69. A start that ends before QEMU runs lets it go
        // now, while StikDebug / StosDebug still answer: later, in the background, iOS may have suspended them, and
        // every stop of the app would wait for them.
        var engineStarted = false
        defer {
            if !interpreter, !engineStarted { jit.releaseDebuggerIfUnneeded(reason: "the VM start ended before QEMU ran") }
        }
        if Task.isCancelled {
            busyMessage = ""
            throw CancellationError()
        }
        guard !runState.isActive else {
            busyMessage = ""
            if runningID == vm.id { return }
            throw failure(1, "Một máy ảo khác đang chạy.")
        }
        if interpreter {
            // One engine per process: a JIT debugger still attached cannot serve this process any more.
            jit.releaseDebuggerIfUnneeded(reason: "the VM starts without JIT")
        }
        busyMessage = interpreter ? "Đang nạp engine QEMU không JIT…" : "Đang nạp engine QEMU…"
        let arch = vm.architecture.rawValue
        let useInterpreter = interpreter
        let shares: Bool
        do {
            shares = try await Task.detached(priority: .userInitiated) { () -> Bool in
                try QEMUEngine.shared.preload(arch: arch, interpreter: useInterpreter)
                return QEMUEngine.shared.supportsVirtFS(arch: arch, interpreter: useInterpreter)
            }.value
        } catch {
            busyMessage = ""
            throw error
        }
        busyMessage = ""
        for kind in ["s", "q", "v"] { unlink(socketPath(kind: kind)) }
        if vm.mode == .desktop, let data = QEMUEngine.dataDirectory,
           !FileManager.default.fileExists(atPath: data.appendingPathComponent("keymaps/en-us").path) {
            throw failure(7, "Bản build này thiếu tệp bàn phím của QEMU (keymaps), nên không mở được màn hình đồ hoạ.")
        }
        consoleBuffer.removeAll()
        heldConsole.removeAll()
        heldConsoleSkipped = 0
        consoleTail = ""
        jit.refresh()
        var args = qemuArguments(vm, bootInstaller: bootInstaller, jitFromDebugger: jit.state == .debugged, shares: shares, interpreter: interpreter)
        // A cloud image's disk is grown before its first boot: start paused, resize over QMP, continue.
        pendingResize = vm.mode == .terminal && !vm.installed && vm.linuxDistro.usesDiskImage
            ? Int64(vm.diskSizeGB) * 1_073_741_824 : nil
        if pendingResize != nil { args.append("-S") }
        runningWithShares = shares
        runningFromInstaller = bootInstaller && vm.hasInstaller
        guestHooksReady = false
        shareStatus = .unknown
        runningWithoutJIT = interpreter
        jitUpgradeAvailable = false
        runState = .starting
        runningID = vm.id
        QEMUStderrCapture.shared.onLine = { [weak self] line in self?.qemuPrinted(line) }
        writeLastLog("$ " + args.joined(separator: " ") + "\n")
        if !interpreter { setJITStartPending(true) }
        do {
            try QEMUEngine.shared.start(arch: arch, interpreter: interpreter, arguments: args) { [weak self] report in
                self?.engineDidExit(report)
            }
        } catch {
            setJITStartPending(false)
            runState = .failed(error.localizedDescription)
            runningID = nil
            throw error
        }
        engineStarted = true
        AppDiagnosticLog.shared.record("vm", "Engine started; mode=\(vm.mode.rawValue), RAM=\(vm.memoryMB) MiB, interpreter=\(interpreter)")
        // The script must be gone once QEMU's code buffer is prepared: one left attached freezes the app in the
        // background (PiP, the way back).
        if !interpreter { jit.confirmDetachedAfterQEMU() }
        if !startedProcessCount {
            startedProcessCount = true
            AlpineRuntimeService.shared.processStarted()
        }
        connectionGeneration = UUID()
        let generation = connectionGeneration
        socketTask = Task { await self.attachSockets(generation: generation) }
    }

    private func attachSockets(generation: UUID) async {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            guard !Task.isCancelled, generation == connectionGeneration, runState.isActive else { return }
            if console == nil, FileManager.default.fileExists(atPath: socketPath(kind: "s")) {
                // The console is for display: past 1 MiB not yet shown, the oldest bytes go.
                let stream = UnixSocketStream(pendingLimit: 1 << 20)
                stream.onData = { [weak self] bytes in
                    guard self?.connectionGeneration == generation else { return }
                    self?.consoleReceived(bytes)
                }
                stream.onClose = { [weak self, weak stream] in
                    guard let self, self.connectionGeneration == generation, self.console === stream else { return }
                    self.console = nil
                }
                if stream.connect(path: socketPath(kind: "s")) { console = stream }
            }
            if qmp == nil, FileManager.default.fileExists(atPath: socketPath(kind: "q")) {
                let stream = UnixSocketStream()
                let client = QMPClient { [weak stream] in stream?.send($0) }
                stream.onData = { [weak self, weak client] bytes in
                    guard self?.connectionGeneration == generation else { return }
                    client?.receive(bytes)
                }
                stream.onClose = { [weak self, weak stream, weak client] in
                    client?.close()
                    guard let self, self.connectionGeneration == generation, self.qmp === stream else { return }
                    self.qmp = nil
                    self.qmpClient = nil
                    if self.runState == .running { self.controlFailure("Mất kết nối điều khiển QEMU.") }
                }
                client.onFailure = { [weak self] reason in self?.controlFailure(reason) }
                if stream.connect(path: socketPath(kind: "q")) {
                    qmp = stream
                    qmpClient = client
                    do {
                        try await client.waitForGreeting()
                        try await client.request("qmp_capabilities")
                        if let size = pendingResize {
                            try await client.request("block_resize", arguments: ["device": "hd0", "size": size])
                            try await client.request("cont")
                            pendingResize = nil
                        }
                        let reply = try await client.request("query-status")
                        guard let status = reply["return"] as? [String: Any], status["running"] as? Bool == true else {
                            throw QMPClient.Failure.protocolError("CPU máy ảo chưa chạy")
                        }
                        guard generation == connectionGeneration, !Task.isCancelled else { return }
                        runState = .running
                        AppDiagnosticLog.shared.record("qmp", "Greeting, capabilities and running status confirmed")
                    } catch {
                        if !Task.isCancelled, generation == connectionGeneration { controlFailure(error.localizedDescription) }
                        return
                    }
                }
            }
            if console != nil && qmp != nil { return }
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
        }
        if generation == connectionGeneration, runState.isActive {
            controlFailure(qmp == nil ? "Không kết nối được QMP sau 60 giây; máy ảo có thể vẫn đang tạm dừng." : "Không kết nối được console serial sau 60 giây.")
        }
    }

    private func controlFailure(_ reason: String) {
        startupFailure = reason
        lastError = reason + " Xem Cityiscoding/Debug.txt."
        AppDiagnosticLog.shared.record("qmp", reason, level: "error")
    }

    private func engineDidExit(_ report: QEMUEngine.ExitReport) {
        // QEMU ended and the app is still here: whatever went wrong did not take the app with it.
        if jitStartUnproven { setJITStartPending(false) }
        // QEMU ended before its brk #0x69: Cityiscoding's script is still attached and waits for nothing.
        JITStatusService.shared.releaseDebuggerIfUnneeded(reason: "QEMU ended")
        socketTask?.cancel()
        socketTask = nil
        connectionGeneration = UUID()
        console?.close()
        qmpClient?.close()
        qmpClient = nil
        qmp?.close()
        console = nil
        qmp = nil
        bridgedPorts.removeAll()
        let wasStopping = runState == .stopping
        AppDiagnosticLog.shared.record("vm", "Engine exited status=\(report.status), exitCall=\(report.viaExit), requested=\(wasStopping)")
        let output = QEMUStderrCapture.shared.runOutput()
        appendLastLog(output + "\n[exit: status \(report.status), via exit(): \(report.viaExit)]\n")
        if report.initFailed || (report.viaExit && !wasStopping) || (!wasStopping && report.status != 0) {
            let diagnosis = diagnoseExit(output)
            let lines = output.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let tail = lines.suffix(6).joined(separator: "\n")
            var detail = diagnosis
            if !tail.isEmpty { detail += (detail.isEmpty ? "" : "\n") + "QEMU: " + tail }
            if detail.isEmpty {
                detail = consoleTail.isEmpty
                    ? "QEMU không in lý do. Log: Cityiscoding/.VMs/qemu-last.log."
                    : "Console cuối: " + String(consoleTail.suffix(300))
            }
            lastExitDetail = detail
            runState = .failed("QEMU dừng (mã \(report.status)). \(detail)")
        } else {
            runState = .stopped
        }
        runningID = nil
        if startedProcessCount {
            startedProcessCount = false
            AlpineRuntimeService.shared.processEnded()
        }
        VMGuestSSH.shared.vmStopped()
        AlpineRuntimeService.shared.vmDidStop()
    }

    /// Waits until QEMU has exited (guest poweroff, quit or crash). Returns false on timeout.
    public func waitForExit(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while runState.isActive {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return true
    }

    // MARK: - Thermal governor

    private static let thermalGovernorKey = "3012.vm.thermalGovernor"
    /// Slows the guest while the iPhone is hot. The emulated CPUs ran flat out with the phone at "serious" for over an
    /// hour while Claude worked (Debug.txt 2026-12-07 11:35–12:41) and the app froze; iOS only lowers clock speed.
    @Published public var thermalGovernor: Bool = UserDefaults.standard.object(forKey: "3012.vm.thermalGovernor") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(thermalGovernor, forKey: Self.thermalGovernorKey)
            updateThermalGovernor()
        }
    }
    /// Share of each second the guest CPUs run (1 = full speed).
    @Published public private(set) var thermalDuty: Double = 1
    private var thermalTask: Task<Void, Never>?
    /// The governor holds the guest stopped right now (QMP `stop` sent, `cont` not yet).
    private var thermalPaused = false

    private func startThermalGovernor() {
        _ = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateThermalGovernor() }
        }
        updateThermalGovernor()
    }

    static func dutyCycle(for state: ProcessInfo.ThermalState, enabled: Bool) -> Double {
        guard enabled else { return 1 }
        switch state {
        case .critical: return 0.4
        case .serious: return 0.65
        default: return 1
        }
    }

    private func updateThermalGovernor() {
        let duty = Self.dutyCycle(for: ProcessInfo.processInfo.thermalState, enabled: thermalGovernor)
        guard duty != thermalDuty else { return }
        thermalDuty = duty
        thermalTask?.cancel()
        thermalTask = nil
        AppDiagnosticLog.shared.record("vm", duty < 1 ? "thermal: guest CPUs run \(Int(duty * 100)) % of the time" : "thermal: guest at full speed")
        guard duty < 1 else { return }
        thermalTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Not while starting, stopping or resizing (they wait on the guest's own progress), nor while an
                // install types into the serial console: input sent while the guest is stopped can overflow the
                // UART's 16-byte FIFO and GRUB / the shell would get a garbled command.
                guard self.runState == .running, !self.startInFlight, self.pendingResize == nil,
                      !VMGuestSetup.shared.phase.isWorking, let client = self.qmpClient else {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                let pause = UInt64((1 - duty) * 1_000_000_000)
                if (try? await client.request("stop", timeout: 3)) != nil {
                    self.thermalPaused = true
                    try? await Task.sleep(nanoseconds: pause)
                    // Always resumed, also when cancelled during the pause.
                    _ = try? await client.request("cont", timeout: 3)
                    self.thermalPaused = false
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000 - pause)
            }
        }
    }

    /// Before a shutdown: the guest must run to see the power button.
    private func releaseThermalPause() async {
        thermalTask?.cancel()
        thermalTask = nil
        thermalDuty = 1
        if thermalPaused, let client = qmpClient {
            _ = try? await client.request("cont", timeout: 3)
            thermalPaused = false
        }
    }

    /// Stops the running VM so another one can start (in a new process): abandons a running install, then
    /// `sync` + a short power-button wait (terminal), a short wait (installed desktop) or nothing (live installer),
    /// then `quit`. The 45 s power-button wait of a normal stop made every switch take up to a minute; QEMU's
    /// `quit` writes its cache to the image, and ext4 replays its journal at the next boot. Returns false when
    /// QEMU still runs.
    public func stopForSwitch() async -> Bool {
        let began = Date()
        await VMGuestSetup.shared.abandonForSwitch()
        guard runState.isActive else { return true }
        let desktop = runningMachine?.mode == .desktop
        if !runningFromInstaller && !desktop { await flushGuest() }
        await stop(force: runningFromInstaller, grace: desktop ? 15 : 10)
        let stopped = await waitForExit(timeout: 15)
        AppDiagnosticLog.shared.record("vm", "switch: VM stopped=\(stopped) in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        return stopped
    }

    /// After `stopForSwitch` with a saved `VMOpenRequest`: QEMU runs one VM per process, so the app reopens itself
    /// (StikDebug / StosDebug, JIT) and the new process starts the requested VM. Returns false when the user must
    /// reopen the app (no enabler, or no-JIT mode).
    public func relaunchForPendingRequest() -> Bool {
        let jit = JITStatusService.shared
        guard cpuMode != .interpreter, jit.activeEnabler != nil else { return false }
        busyMessage = "Đang mở lại Cityiscoding để khởi động máy ảo đã chọn…"
        AppDiagnosticLog.shared.record("vm", "switch: relaunching with JIT to start the selected VM")
        jit.relaunchWithJIT(forVMStart: true)
        return true
    }

    /// ACPI power button (the guest shuts down cleanly and flushes its disk), then `quit` if it does not.
    public func stop(force: Bool = false, grace: TimeInterval = 45) async {
        guard runState.isActive else { return }
        let began = Date()
        let name = runningMachine?.name ?? "?"
        await releaseThermalPause()
        defer { updateThermalGovernor() }
        runState = .stopping
        // A live installer (Alpine's ISO has no acpid) ignores the power button: switching VMs waited the full 45 s,
        // ~60 s with the SSH sync (on-device test, 2026-12-07). It keeps nothing worth a clean shutdown.
        let skipACPI = force || runningFromInstaller
        if !skipACPI {
            sendQMP("system_powerdown")
            if await waitForExit(timeout: grace) {
                AppDiagnosticLog.shared.record("vm", "stopped \(name) by the power button in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
                return
            }
            AppDiagnosticLog.shared.record("vm", "\(name) did not power off within \(Int(grace)) s: quitting QEMU", level: "warning")
        }
        _ = await requestQMP("quit")
        AppDiagnosticLog.shared.record("vm", "stopped \(name) with quit\(skipACPI ? " (live installer / forced)" : "") in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        if !(await waitForExit(timeout: 10)) {
            lastError = "QEMU chưa dừng sau lệnh thoát. Không khởi động VM khác; đóng hẳn app rồi mở lại."
            AppDiagnosticLog.shared.record("vm", "Stop timed out; engine ownership retained", level: "error")
        }
    }

    /// Ports already forwarded with `hostfwd_add` in this QEMU run.
    private var bridgedPorts: Set<Int> = []

    /// Makes iPhone 127.0.0.1:`port` reach the CLI listening on the VM's own 127.0.0.1:`port` (browser OAuth
    /// callbacks): QEMU forwards the host port to the guest's network address, where a relay (socat, ~10 minutes)
    /// passes it on to the guest's loopback. Returns false when the VM is not running or the port is reserved.
    @discardableResult
    public func bridgeLoopbackPort(_ port: Int) async -> Bool {
        guard runState.isActive, (1024...65535).contains(port), port != primary?.sshPort else { return false }
        if !bridgedPorts.contains(port) {
            let command = "hostfwd_add net0 tcp:127.0.0.1:\(port)-:\(port)"
            qmp?.send(Array("{\"execute\":\"human-monitor-command\",\"arguments\":{\"command-line\":\"\(command)\"}}\n".utf8))
            bridgedPorts.insert(port)
        }
        let relay = """
        command -v socat >/dev/null 2>&1 || apk --wait 60 add --no-cache socat >/dev/null 2>&1
        IP=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)
        [ -n "$IP" ] || IP=10.0.2.15
        # The pattern comes from a variable: written literally, pkill -f would match (and kill) this very script.
        L=TCP-LISTEN
        pkill -f "socat $L:\(port),bind=" 2>/dev/null
        # Node servers listening on "localhost" may only be on ::1.
        TARGET=TCP:127.0.0.1:\(port)
        socat -u /dev/null TCP:127.0.0.1:\(port) 2>/dev/null || { socat -u /dev/null 'TCP6:[::1]:\(port)' 2>/dev/null && TARGET='TCP6:[::1]:\(port)'; }
        nohup timeout 21600 socat $L:\(port),bind=$IP,reuseaddr,fork "$TARGET" >/dev/null 2>&1 &
        echo relay-ok
        """
        let result = await VMGuestSSH.shared.run(relay, timeout: 90)
        return result.output.contains("relay-ok")
    }

    /// Desktop VM controls (power / reset).
    public func resetMachine() { sendQMP("system_reset") }

    /// Ends an install inside the running QEMU: takes the installer disc out and resets the machine, which then boots
    /// from its disk. Starting a second QEMU in the same process needs a new JIT region (on iOS 26 another trip to
    /// StikDebug) and runs on the first run's global state, which crashed the app. Returns false without QMP.
    public func rebootFromDisk() async -> Bool {
        guard !Task.isCancelled, runState.isActive else { return false }
        guard await ejectRunningInstaller(), !Task.isCancelled else { return false }
        VMGuestSSH.shared.vmStopped()
        AlpineRuntimeService.shared.vmDidStop()
        guestHooksReady = false
        return await requestQMP("system_reset")
    }
    /// Resolve the actual block backend: usb-storage exposes a child SCSI device, not its parent QOM id.
    private func ejectRunningInstaller() async -> Bool {
        guard let client = qmpClient else { controlFailure("QMP chưa sẵn sàng để rút đĩa cài."); return false }
        do {
            let reply = try await client.request("query-block")
            guard let blocks = reply["return"] as? [[String: Any]],
                  let installer = blocks.first(where: { $0["device"] as? String == "cd0" }),
                  installer["removable"] as? Bool == true else {
                throw QMPClient.Failure.protocolError("Không tìm thấy backend cd0 có thể rút")
            }
            // 'device' is the backend name reported by query-block for both scsi-cd and usb-storage.
            try await client.request("eject", arguments: ["device": "cd0", "force": true])
            let verify = try await client.request("query-block")
            guard let after = verify["return"] as? [[String: Any]],
                  let empty = after.first(where: { $0["device"] as? String == "cd0" }), empty["inserted"] == nil else {
                throw QMPClient.Failure.protocolError("Đĩa cài vẫn còn sau lệnh eject")
            }
            return true
        } catch {
            if !Task.isCancelled { controlFailure(error.localizedDescription) }
            return false
        }
    }

    /// The saved installed flag changes only after QEMU confirms that the installer is out.
    @discardableResult
    public func ejectInstaller(_ vm: VirtualMachineConfig) async -> Bool {
        guard runningID == vm.id, await ejectRunningInstaller() else { return false }
        var updated = machines.first { $0.id == vm.id } ?? vm
        updated.installed = true
        self.update(updated)
        return true
    }
    public func pressPowerButton() { sendQMP("system_powerdown") }

    private func sendQMP(_ command: String) {
        qmp?.send(Array("{\"execute\":\"\(command)\"}\n".utf8))
    }

    /// Returns false with the precise control failure retained for the setup screen.
    private func requestQMP(_ command: String, arguments: [String: Any] = [:], timeout: TimeInterval = 15) async -> Bool {
        guard let client = qmpClient else {
            if !Task.isCancelled { controlFailure("Kênh điều khiển QEMU chưa sẵn sàng (\(command)).") }
            return false
        }
        do {
            try await client.request(command, arguments: arguments, timeout: timeout)
            return true
        } catch {
            if !Task.isCancelled, command != "quit" || runState.isActive { controlFailure(error.localizedDescription) }
            return false
        }
    }

    // MARK: - Serial console

    /// Console bytes waiting to be drawn: printed while the app was in the background (only the newest
    /// `heldConsoleLimit` kept), or arrived while those are still being drawn. Order is kept: one queue.
    private var heldConsole: [UInt8] = []
    private var heldConsoleSkipped = 0
    private var drainingConsole = false
    private var consoleForegroundObserver: NSObjectProtocol?
    private static let heldConsoleLimit = 128 * 1024
    private static let consoleSlice = 4 * 1024

    /// Feeds the console views (SwiftTerm). In the background nothing is drawn anyway, and parsing every byte there
    /// kept the main thread busy behind the PiP window: the bytes wait, and once the app is back only the newest
    /// 128 KB are drawn, 4 KB per display refresh, so the way back from PiP stays responsive.
    private func deliverToConsoleViews(_ bytes: [UInt8]) {
        // Installer expect/control must see every byte even while PiP is in the background. Only drawing is held.
        for listener in Array(consoleControlListeners.values) { listener(bytes) }
        guard !consoleListeners.isEmpty else {
            heldConsole.removeAll()
            heldConsoleSkipped = 0
            return
        }
        let background = UIApplication.shared.applicationState != .active
        guard background || drainingConsole || !heldConsole.isEmpty || bytes.count > Self.consoleSlice else {
            for listener in consoleListeners.values { listener(bytes) }
            return
        }
        heldConsole.append(contentsOf: bytes)
        if heldConsole.count > Self.heldConsoleLimit {
            let excess = heldConsole.count - Self.heldConsoleLimit
            heldConsole.removeFirst(excess)
            heldConsoleSkipped += excess
        }
        if background { drawHeldConsoleOnReturn() } else { startDrawingHeldConsole() }
    }

    private func drawHeldConsoleOnReturn() {
        guard consoleForegroundObserver == nil else { return }
        consoleForegroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in VirtualMachineService.shared.startDrawingHeldConsole() }
        }
    }

    private func startDrawingHeldConsole() {
        guard UIApplication.shared.applicationState == .active else { drawHeldConsoleOnReturn(); return }
        if let observer = consoleForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
            consoleForegroundObserver = nil
        }
        guard !drainingConsole, !heldConsole.isEmpty else { return }
        if heldConsoleSkipped > 0 {
            AppDiagnosticLog.shared.record("vm", "console: \(heldConsoleSkipped / 1024) KiB printed in the background not drawn, newest \(heldConsole.count / 1024) KiB drawn")
            heldConsole = Array("\r\n\u{1B}[0;2m[… bỏ qua \(heldConsoleSkipped / 1024) KB console in ra lúc app ở nền]\u{1B}[0m\r\n".utf8) + heldConsole
            heldConsoleSkipped = 0
        }
        drainingConsole = true
        drawHeldConsoleSlice()
    }

    private func drawHeldConsoleSlice() {
        guard UIApplication.shared.applicationState == .active else {
            drainingConsole = false
            drawHeldConsoleOnReturn()
            return
        }
        let count = min(Self.consoleSlice, heldConsole.count)
        let chunk = Array(heldConsole.prefix(count))
        heldConsole.removeFirst(count)
        for listener in consoleListeners.values { listener(chunk) }
        guard !heldConsole.isEmpty, !consoleListeners.isEmpty else {
            drainingConsole = false
            heldConsole.removeAll()
            return
        }
        // Leave a display refresh between slices, rather than filling every main-queue turn during PiP restore.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in self?.drawHeldConsoleSlice() }
    }

    public func addConsoleListener(rendering: Bool = true, _ listener: @escaping ([UInt8]) -> Void) -> UUID {
        let id = UUID()
        if !rendering {
            consoleControlListeners[id] = listener
            return id
        }
        // A new view starts from `consoleBuffer`, which already holds what was waiting.
        if consoleListeners.isEmpty { heldConsole.removeAll(); heldConsoleSkipped = 0 }
        consoleListeners[id] = listener
        return id
    }

    public func removeConsoleListener(_ id: UUID) {
        consoleListeners[id] = nil
        consoleControlListeners[id] = nil
    }

    public func sendToConsole(_ bytes: [UInt8]) {
        console?.send(bytes)
    }

    public func sendToConsole(_ text: String) {
        sendToConsole(Array(text.utf8))
    }

    // MARK: - Preflight and exit diagnosis

    /// Fixes what would make `qemu_init` call exit(): a host SSH port already taken, an EFI variable store whose size
    /// does not match the firmware, guest RAM above what this device can map. Returns the (saved) corrected config.
    private func preflight(_ original: VirtualMachineConfig) throws -> VirtualMachineConfig {
        var vm = original
        var changed = false
        let availableMB = Int(os_proc_available_memory() / 1_048_576)
        let reserveMB = Self.translationCacheMB + (vm.mode == .desktop ? 384 : 256)
        let minimum = vm.mode == .terminal ? vm.linuxDistro.minMemoryMB : 512
        // Runtime only (not saved): what fits changes with what else is open on the iPhone.
        if vm.mode == .terminal, vm.autoMemory,
           let sized = Self.autoMemoryMB(current: vm.memoryMB, minimum: minimum, availableMB: availableMB, reserveMB: reserveMB),
           sized != vm.memoryMB {
            AppDiagnosticLog.shared.record("memory", "Auto RAM \(vm.memoryMB) → \(sized) MiB")
            vm.memoryMB = sized
        }
        let growth = vm.mode == .terminal && vm.autoMemory ? ", Auto RAM grows to \(Self.autoMemoryGrowthLimitMB) MiB at most" : ""
        AppDiagnosticLog.shared.record("memory", "Available=\(availableMB) MiB, guest=\(vm.memoryMB) MiB, reserve=\(reserveMB) MiB\(growth)")
        guard vm.memoryMB >= minimum, vm.memoryMB <= Self.maximumMemoryMB,
              availableMB == 0 || vm.memoryMB + reserveMB <= availableMB else {
            throw NSError(domain: "VM", code: 8, userInfo: [NSLocalizedDescriptionKey:
                "Không đủ ngân sách bộ nhớ: VM cần \(vm.memoryMB) MB RAM và khoảng \(reserveMB) MB cho engine/màn hình; app còn \(availableMB) MB. Giảm RAM trong cấu hình (không dưới \(minimum) MB) hoặc đóng ứng dụng khác."])
        }
        if !Self.portIsFree(vm.sshPort) {
            if let port = (22022...22122).first(where: { $0 != vm.sshPort && Self.portIsFree($0) }) {
                vm.sshPort = port
                changed = true
            }
        }
        if let code = firmware(for: vm)?.code {
            let vars = efiVarsURL(for: vm)
            let size = { (url: URL) -> Int in
                ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? -1
            }
            if FileManager.default.fileExists(atPath: vars.path), size(vars) != size(code) {
                try? FileManager.default.removeItem(at: vars)
                prepareEFIVars(for: vm)
                if FileManager.default.fileExists(atPath: vars.path), size(vars) != size(code) {
                    // Still not a pflash-sized store: boot with -bios (no persistent boot entries) instead of failing.
                    try? FileManager.default.removeItem(at: vars)
                }
            }
        }
        if changed { update(vm) }
        return vm
    }

    /// Whether 127.0.0.1:<port> can be bound (QEMU's hostfwd exits when it cannot).
    nonisolated static func portIsFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    /// Reads QEMU's last words and changes the saved settings so the next start (after the app restart QEMU's
    /// exit() requires) avoids the same failure. Returns a short explanation, or "" when nothing is recognised.
    private func diagnoseExit(_ output: String) -> String {
        let text = output.lowercased()
        guard !text.isEmpty else { return "" }
        let vm = runningID.flatMap { id in machines.first { $0.id == id } }
        if text.contains("translator buffer") || text.contains("code_gen_buffer") || text.contains("tcg") && text.contains("failed to initialize") {
            UserDefaults.standard.set(true, forKey: Self.reducedTBKey)
            return "QEMU không cấp được vùng JIT (bộ đệm dịch mã). Lần sau Cityiscoding dùng bộ đệm nhỏ hơn; hãy đóng hẳn Cityiscoding, mở lại và bấm Cài đặt để Cityiscoding tự mở StikDebug / StosDebug."
        }
        if text.contains("cannot set up guest memory") || text.contains("cannot allocate memory") || text.contains("out of memory") {
            if var vm {
                vm.memoryMB = max(512, min(vm.memoryMB / 2, 1024))
                update(vm)
                return "Không đủ bộ nhớ cho RAM máy ảo. Đã giảm RAM xuống \(vm.memoryMB) MB cho lần sau."
            }
            return "Không đủ bộ nhớ cho RAM máy ảo. Hãy giảm RAM rồi thử lại."
        }
        if text.contains("hostfwd") || text.contains("host forwarding") || text.contains("address already in use") {
            if var vm, let port = (22022...22122).first(where: { $0 != vm.sshPort && Self.portIsFree($0) }) {
                vm.sshPort = port
                update(vm)
            }
            return "Cổng SSH của máy ảo đang bị chiếm. Đã đổi cổng cho lần sau."
        }
        if text.contains("pflash") || text.contains("block backend provides") || text.contains("device requires") {
            if let vm { try? FileManager.default.removeItem(at: efiVarsURL(for: vm)) }
            return "File NVRAM (EFI) không hợp lệ. Đã xoá để tạo lại ở lần sau."
        }
        if text.contains("could not open") || text.contains("no such file") || text.contains("permission denied") {
            return "QEMU không mở được ổ đĩa / ISO. Kiểm tra lại file ISO hoặc cài lại máy ảo."
        }
        if text.contains("invalid") || text.contains("unsupported") || text.contains("not found") || text.contains("unknown") {
            return "QEMU từ chối một tuỳ chọn khởi động (xem dòng QEMU bên dưới)."
        }
        return ""
    }

    private var lastLogURL: URL { rootDirectory.appendingPathComponent("qemu-last.log") }

    private func writeLastLog(_ text: String) {
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: lastLogURL, options: .atomic)
    }

    private func appendLastLog(_ text: String) {
        guard let handle = try? FileHandle(forWritingTo: lastLogURL) else { return writeLastLog(text) }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data(text.utf8))
    }

    /// A line QEMU printed on stderr while running: shown in the console in yellow.
    private func qemuPrinted(_ line: String) {
        guard runState.isActive else { return }
        consoleReceived(Array("\r\n\u{1B}[33m[QEMU] \(line)\u{1B}[0m\r\n".utf8))
    }

    private func consoleReceived(_ bytes: [UInt8]) {
        // Guest output means translated code runs: this JIT start worked.
        if jitStartUnproven { setJITStartPending(false) }
        consoleBuffer.append(contentsOf: bytes)
        if consoleBuffer.count > 512 * 1024 { consoleBuffer.removeFirst(consoleBuffer.count - 384 * 1024) }
        // Only the end matters for the tail (a coalesced read can be a megabyte).
        let text = ClaudeCodeSSHService.stripANSI(String(decoding: bytes.suffix(4096), as: UTF8.self)).replacingOccurrences(of: "\r", with: "")
        consoleTail = String((consoleTail + text).suffix(2000))
        deliverToConsoleViews(bytes)
        // A slow emulated boot can make systemd give up on a partition and stop at an emergency prompt nobody can
        // answer (root is locked): press Enter so the boot continues.
        if let vm = runningMachine, vm.linuxDistro.family != .alpine, consoleTail.hasSuffix("Press Enter to continue.\n"),
           Date().timeIntervalSince(lastEmergencyEnter) > 60 {
            lastEmergencyEnter = Date()
            sendToConsole("\n")
        }
    }
}

/// SHA-256 / SHA-512 (by the expected digest's length) fed in file order by `SegmentedDownloader`'s hasher thread.
final class CryptoStreamingDigest: StreamingDigest {
    private let long: Bool
    private var sha256 = SHA256()
    private var sha512 = SHA512()

    init(long: Bool) { self.long = long }

    func update(_ bytes: UnsafeRawBufferPointer) {
        if long { sha512.update(bufferPointer: bytes) } else { sha256.update(bufferPointer: bytes) }
    }

    func hexDigest() -> String {
        let bytes: [UInt8] = long ? Array(sha512.finalize()) : Array(sha256.finalize())
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// A unix-domain stream socket client (QEMU's serial console and QMP). Callbacks run on the main thread.
///
/// Reads are coalesced: bytes collect off the main thread and at most one hop to the main queue is pending at a time,
/// which takes everything read so far. Until 8.6.3 every read (up to 16 KB) was its own `DispatchQueue.main.async`
/// block. During a terminal setup the serial console prints without pause; with the app in the background behind the
/// PiP window (QEMU's threads busy, the phone hot) the main thread fell behind and those blocks piled up without limit,
/// so the tap on the PiP window's "back to the app" button met a main queue that first had to work through all of them.
final class UnixSocketStream {
    var onData: (([UInt8]) -> Void)?
    var onClose: (() -> Void)?
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "3012.vm.socket")
    private let lock = NSLock()
    /// Most bytes kept while the main thread has not taken them; older ones are dropped (nil: keep all, for QMP,
    /// whose messages must arrive whole).
    private let pendingLimit: Int?
    /// Read but not yet handed to the main thread, and whether a hop to take them is queued. Guarded by `lock`.
    private var pending: [UInt8] = []
    private var deliveryQueued = false
    private var droppedBytes = 0

    init(pendingLimit: Int? = nil) {
        self.pendingLimit = pendingLimit
    }

    /// Bytes dropped so far because the main thread fell behind (console only).
    var dropped: Int { lock.lock(); defer { lock.unlock() }; return droppedBytes }

    /// Runs on the socket queue.
    private func enqueue(_ chunk: ArraySlice<UInt8>) {
        lock.lock()
        pending.append(contentsOf: chunk)
        if let limit = pendingLimit, pending.count > limit {
            let excess = pending.count - limit
            pending.removeFirst(excess)
            droppedBytes += excess
        }
        let schedule = !deliveryQueued
        deliveryQueued = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let bytes = self.pending
            self.pending.removeAll(keepingCapacity: true)
            self.deliveryQueued = false
            self.lock.unlock()
            if !bytes.isEmpty { self.onData?(bytes) }
        }
    }

    func connect(path: String) -> Bool {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        var noSigPipe: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else {
            Darwin.close(sock)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(sock)
            return false
        }
        lock.lock()
        fd = sock
        lock.unlock()
        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let n = read(sock, &buffer, buffer.count)
            if n > 0 {
                self.enqueue(buffer[0..<n])
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                self.source?.cancel()
            }
        }
        source.setCancelHandler { [weak self] in
            self?.lock.lock()
            if self?.fd == sock { self?.fd = -1 }
            self?.lock.unlock()
            Darwin.close(sock)
            DispatchQueue.main.async { self?.onClose?() }
        }
        self.source = source
        source.resume()
        return true
    }

    func send(_ bytes: [UInt8]) {
        lock.lock(); let sock = fd; lock.unlock()
        guard sock >= 0, !bytes.isEmpty else { return }
        queue.async { [self] in
            var offset = 0
            while offset < bytes.count {
                lock.lock(); let active = fd == sock; lock.unlock()
                guard active else { return }
                let n = bytes[offset...].withUnsafeBufferPointer { write(sock, $0.baseAddress, $0.count) }
                if n <= 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return
                }
                offset += n
            }
        }
    }

    func close() {
        lock.lock()
        let sock = fd
        fd = -1
        lock.unlock()
        // shutdown wakes a blocked read/write; the queue's cancel handler alone owns close().
        if sock >= 0 { shutdown(sock, SHUT_RDWR) }
        source?.cancel()
        source = nil
    }
}
