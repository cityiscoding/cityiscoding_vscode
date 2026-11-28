import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SwiftTerm

/// Mandatory first-run setup of the terminal VM (UTM-style): choose a command-line ISO (Alpine is downloaded and
/// verified automatically, or pick one from Files), set RAM / CPU / disk, then wait while Cityiscoding boots it, installs
/// the system onto the VM's disk and boots that disk. The terminal is only available once this succeeded.
struct VMSetupView: View {
    @ObservedObject var preferences: EditorPreferences
    /// Lets the user leave only when the VM cannot work on this device/build (no engine, no JIT, failure).
    var onSkip: () -> Void

    @ObservedObject private var vms = VirtualMachineService.shared
    @ObservedObject private var setup = VMGuestSetup.shared
    @ObservedObject private var jit = JITStatusService.shared

    @State private var isoURL: URL?
    @State private var isoIsDownloaded = false
    @State private var downloading = false
    @State private var downloadNote = ""
    @State private var showImporter = false
    @State private var memoryMB = VirtualMachineService.recommendedMemoryMB
    @State private var cpuCount = VirtualMachineService.recommendedCPUCount
    @State private var diskGB = 16
    @State private var preparing = false
    @State private var showConsole = true

    private var engineReady: Bool { vms.engineSupports(.aarch64) }

    private var existingPrimary: VirtualMachineConfig? { vms.primary }

    var body: some View {
        CompatibleNavigationContainer {
            Form {
                intro
                if !engineReady {
                    Section {
                        Label(preferences.tr("Bản build này không kèm engine QEMU aarch64.", "This build does not include the aarch64 QEMU engine."),
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                } else if setup.phase == .idle || isFailed {
                    if let vm = existingPrimary, vm.installed {
                        resumeSection(vm)
                    } else {
                        isoSection
                        configSection
                    }
                    storageSection
                    jitSection
                    startSection
                }
                if setup.phase != .idle {
                    progressSection
                }
                if setup.phase != .idle || vms.runState.isActive {
                    Section {
                        Toggle(preferences.tr("Hiện console", "Show console"), isOn: $showConsole)
                        if showConsole {
                            VMConsoleView()
                                .frame(height: 300)
                                .listRowInsets(EdgeInsets())
                        }
                    } footer: {
                        Text(preferences.tr("Console serial của máy ảo. Bạn có thể gõ trực tiếp nếu trình cài đặt hỏi thêm.",
                                            "The VM's serial console. You can type here if the installer asks something."))
                    }
                }
                if canSkip {
                    Section {
                        Button(preferences.tr("Để sau (chưa có terminal)", "Later (no terminal yet)"), role: .cancel) { onSkip() }
                    } footer: {
                        Text(preferences.tr("Editor vẫn dùng được; terminal, extension và agent chạy lệnh cần máy ảo này.",
                                            "The editor still works; the terminal, extensions and agent commands need this VM."))
                    }
                }
            }
            .navigationTitle(preferences.tr("Thiết lập máy ảo terminal", "Set up the terminal VM"))
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.isoTypes) { result in
                if case .success(let url) = result {
                    isoURL = url
                    isoIsDownloaded = false
                }
            }
            .onAppear {
                jit.refresh()
                // Keep what the last attempt saved (Cityiscoding lowers RAM after an out-of-memory QEMU exit).
                if let vm = existingPrimary, !vm.installed {
                    memoryMB = min(vm.memoryMB, VirtualMachineService.maximumMemoryMB)
                    cpuCount = max(1, vm.cpuCount)
                }
                if isoURL == nil, let cached = vms.cachedAlpineISO() {
                    isoURL = cached
                    downloadNote = preferences.tr("Dùng lại ISO đã tải trước đó.", "Reusing the ISO downloaded earlier.")
                }
            }
        }
    }

    /// Anything already running: a second tap must not create or start a second VM.
    private var isBusy: Bool {
        preparing || downloading || setup.phase.isWorking || vms.startInFlight || vms.runState.isActive
    }

    private var isFailed: Bool {
        if case .failed = setup.phase { return true }
        return false
    }

    private var canSkip: Bool {
        !engineReady || isFailed || setup.phase == .needsRelaunch
            || (!jit.isEnabled && !vms.interpreterAvailable() && !setup.phase.isWorking)
    }

    private static var isoTypes: [UTType] {
        [UTType(filenameExtension: "iso"), UTType(filenameExtension: "img"), .diskImage, .data].compactMap { $0 }
    }

    // MARK: - Sections

    private var intro: some View {
        Section {
            Text(preferences.tr(
                "Terminal của Cityiscoding là một máy ảo Linux thật (QEMU, giống UTM). Lần đầu cần cài một hệ điều hành dòng lệnh từ ISO vào ổ đĩa ảo lưu trên iPhone (Tệp → Cityiscoding → VMs). Hệ thống chạy từ ổ đĩa, không chạy từ RAM, nên mọi gói và file đều còn sau khi tắt app.",
                "Cityiscoding's terminal is a real Linux virtual machine (QEMU, like UTM). The first time, a command-line OS is installed from an ISO onto a virtual disk stored on the iPhone (Files → Cityiscoding → VMs). It runs from that disk, not from RAM, so packages and files survive closing the app."
            ))
            .font(.system(size: 13))
        }
    }

    private var isoSection: some View {
        Section {
            Button {
                Task { await downloadAlpine() }
            } label: {
                Label(preferences.tr("Tải Alpine Linux (virt, aarch64) — khuyên dùng", "Download Alpine Linux (virt, aarch64) — recommended"),
                      systemImage: "arrow.down.circle")
            }
            .disabled(downloading)
            Button {
                showImporter = true
            } label: {
                Label(preferences.tr("Chọn file ISO từ Tệp…", "Choose an ISO from Files…"), systemImage: "opticaldisc")
            }
            .disabled(downloading)
            if downloading || !downloadNote.isEmpty {
                HStack {
                    if downloading { ProgressView() }
                    Text(downloadNote).font(.system(size: 12)).foregroundColor(.secondary)
                }
            }
            if let isoURL {
                Label(isoURL.lastPathComponent, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(.green)
            }
        } header: {
            Text(preferences.tr("1. Đĩa cài đặt (ISO)", "1. Installer (ISO)"))
        } footer: {
            Text(preferences.tr(
                "Chỉ hỗ trợ ISO dòng lệnh cho ARM64 (aarch64). Với Alpine, Cityiscoding tự cài vào ổ đĩa. ISO khác: cài thủ công trong console vào /dev/vda, thêm khoá SSH của Cityiscoding cho root rồi khởi động lại.",
                "Command-line ARM64 (aarch64) ISOs only. Alpine is installed onto the disk automatically. Other ISOs: install manually in the console onto /dev/vda, add Cityiscoding's SSH key for root, then reboot."
            ))
        }
    }

    private var configSection: some View {
        Section {
            Stepper(value: $memoryMB, in: 256...VirtualMachineService.maximumMemoryMB, step: 256) {
                Text(verbatim: "RAM: \(memoryMB) MB")
            }
            Stepper(value: $cpuCount, in: 1...max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))) {
                Text(verbatim: "CPU: \(cpuCount)")
            }
            Stepper(value: $diskGB, in: 4...256, step: 4) {
                Text(verbatim: preferences.tr("Ổ đĩa: \(diskGB) GB (thưa — chỉ chiếm chỗ khi ghi)", "Disk: \(diskGB) GB (sparse — uses space only when written)"))
            }
        } header: {
            Text(preferences.tr("2. Cấu hình", "2. Configuration"))
        } footer: {
            Text(preferences.tr(
                "Mặc định được chọn theo máy này (\(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) RAM, \(ProcessInfo.processInfo.activeProcessorCount) nhân). Máy ảo dùng CPU Cortex-A72 giả lập với TCG đa luồng — nhanh nhất cho iPhone.",
                "Defaults are picked for this device (\(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) RAM, \(ProcessInfo.processInfo.activeProcessorCount) cores). The VM uses an emulated Cortex-A72 with multi-threaded TCG — the fastest setup on iPhone."
            ))
        }
    }

    /// Where the VM (disk image, ISO cache) and the guest's /root and /home are kept. Files opens in the app's own
    /// "Cityiscoding" folder; any folder of Files can be chosen (On My iPhone, iCloud Drive, a USB drive…).
    private var storageSection: some View {
        Section {
            Label(vms.storageDisplayName, systemImage: vms.usesCustomStorage ? "folder.badge.gearshape" : "folder")
                .font(.system(size: 13, weight: .semibold))
            Button {
                NativeDocumentPickerPresenter.shared.presentResourcePicker(mode: .folder, startDirectory: VirtualMachineService.appDocuments) { resources in
                    guard let folder = resources.first?.url else { return }
                    Task { await vms.setStorageFolder(folder, moveExisting: true) }
                }
            } label: {
                Label(preferences.tr("Chọn thư mục khác…", "Choose another folder…"), systemImage: "folder.badge.plus")
            }
            .disabled(vms.runState.isActive || vms.relocating)
            if vms.usesCustomStorage {
                Button {
                    Task { await vms.setStorageFolder(nil, moveExisting: true) }
                } label: {
                    Label(preferences.tr("Dùng thư mục của app (mặc định)", "Use the app's folder (default)"), systemImage: "arrow.uturn.backward")
                }
                .disabled(vms.runState.isActive || vms.relocating)
            }
            Toggle(preferences.tr("Lưu /root và /home ra thư mục chia sẻ", "Keep /root and /home in the shared folder"), isOn: $vms.linuxHomesShared)
                .disabled(vms.runState.isActive)
            if vms.relocating { ProgressView() }
            if !vms.storageNote.isEmpty {
                Text(vms.storageNote).font(.system(size: 12)).foregroundColor(.secondary)
            }
        } header: {
            Text(preferences.tr("Thư mục lưu máy ảo", "VM storage folder"))
        } footer: {
            Text(preferences.tr(
                "Mặc định: Tệp › Trên iPhone › \(AppBrand.name) › Linux (gói gọn mọi thứ: Linux/VMs = ổ đĩa, ISO; Linux/Files/<tên máy> = /root và /home của Linux, thêm/sửa/xoá được ngay trong app Tệp; Linux/Alpine = terminal Alpine). /workspace là thư mục dự án. /dev, /proc, /sys, /run, /tmp là hệ thống ảo của nhân Linux, chỉ có trong RAM; /usr, /etc, /var (gói đã cài) nằm trong disk.img vì cần quyền sở hữu và file thiết bị của Linux.",
                "Default: Files › On My iPhone › \(AppBrand.name) › Linux (one folder for everything: Linux/VMs = disk, ISO; Linux/Files/<VM name> = Linux's /root and /home, editable right in the Files app; Linux/Alpine = the Alpine terminal). /workspace is the projects folder. /dev, /proc, /sys, /run, /tmp are kernel/RAM filesystems; /usr, /etc, /var (installed packages) stay in disk.img because they need Linux ownership and device files."
            ))
        }
    }

    private var jitSection: some View {
        Section {
            if vms.interpreterAvailable() {
                Picker(preferences.tr("Chế độ CPU", "CPU mode"), selection: $vms.cpuMode) {
                    ForEach(VirtualMachineService.CPUMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .font(.system(size: 13))
                Text(vms.cpuSummary).font(.system(size: 12)).foregroundColor(.secondary)
            }
            Label(jit.isEnabled ? preferences.tr("JIT đang bật", "JIT is on") : preferences.tr("JIT đang tắt", "JIT is off"),
                  systemImage: jit.isEnabled ? "bolt.fill" : "bolt.slash")
                .foregroundColor(jit.isEnabled ? .green : .orange)
            if jit.usesScript {
                Label(preferences.tr("iOS 26 (TXM): Cityiscoding tự mở StikDebug / StosDebug kèm script JIT riêng mỗi lần khởi động máy ảo, rồi debugger tự tách ra. Nếu bạn mở Cityiscoding từ StikDebug / StosDebug, Cityiscoding dùng luôn script đang gắn.",
                                     "iOS 26 (TXM): Cityiscoding opens StikDebug / StosDebug with its own JIT script for every VM start; the debugger detaches afterwards. If you launched Cityiscoding from StikDebug / StosDebug, Cityiscoding uses the script already attached."),
                      systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            }
            Picker(preferences.tr("Trình bật JIT", "JIT enabler"), selection: $jit.preferredEnabler) {
                ForEach(JITStatusService.Enabler.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .font(.system(size: 13))
            if jit.activeEnabler == nil {
                Text(preferences.tr("Chưa thấy StikDebug hay StosDebug trên máy.", "Neither StikDebug nor StosDebug is installed."))
                    .font(.system(size: 12)).foregroundColor(.orange)
            }
            if !jit.isEnabled || (jit.usesScript && !jit.debuggerAttached) {
                Button(preferences.tr("Bật JIT bằng \(jit.activeEnabler?.title ?? "StikDebug") ngay", "Enable JIT with \(jit.activeEnabler?.title ?? "StikDebug") now")) {
                    jit.requestForVirtualMachine()
                }
                .disabled(isBusy)
            }
            if !jit.detail.isEmpty {
                Text(jit.detail).font(.system(size: 12)).foregroundColor(.secondary)
            }
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 {
                Toggle(preferences.tr("Luôn gửi script JIT cho StikDebug", "Always send the JIT script to StikDebug"), isOn: $jit.forceScript)
                    .font(.system(size: 13))
            }
        } header: {
            Text("JIT")
        } footer: {
            Text(vms.interpreterAvailable()
                 ? preferences.tr(
                    "Có JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU dịch mã máy ảo sang mã máy thật nên nhanh nhất. Không có JIT, Cityiscoding chạy cùng máy ảo bằng trình thông dịch (engine của UTM SE): cài đặt và khởi động lâu hơn, lệnh nặng (apk, npm, biên dịch) chậm hơn nhiều lần, nhưng gõ lệnh thường vẫn dùng được. Ổ đĩa giữ nguyên, nên bật JIT sau này chỉ làm máy ảo nhanh hơn. Khi không JIT, bộ công cụ lập trình vẫn tự cài nền ngay khi có mạng nhưng ở mức ưu tiên thấp nhất, nên terminal vẫn gõ được.",
                    "With JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU translates guest code to real machine code, the fastest mode. Without JIT, Cityiscoding runs the same VM with an interpreter (UTM SE's engine): setup and boot take longer and heavy commands (apk, npm, compilers) are several times slower, but everyday shell use works. The disk stays the same, so enabling JIT later only makes the VM faster. Without JIT, toolchains are not installed in the background (install them from the terminal menu).")
                 : preferences.tr(
                    "QEMU dịch mã máy ảo bằng JIT. Không có JIT (StikDebug, StosDebug, SideStore, AltStore hoặc TrollStore) máy ảo không chạy được. Bấm Cài đặt sẽ tự yêu cầu JIT nếu cần.",
                    "QEMU translates guest code with JIT. Without JIT (StikDebug, StosDebug, SideStore, AltStore or TrollStore) the VM cannot run. Install asks for JIT when needed."))
        }
    }

    private func resumeSection(_ vm: VirtualMachineConfig) -> some View {
        Section {
            Text(preferences.tr("Hệ thống đã được cài trên ổ đĩa của “\(vm.name)”.", "The system is installed on “\(vm.name)”'s disk."))
            Button {
                setup.finishFromDisk(vm)
            } label: {
                Label(preferences.tr("Khởi động từ ổ đĩa", "Boot from disk"), systemImage: "play.fill")
            }
            .disabled(isBusy)
        }
    }

    private var startSection: some View {
        Section {
            Button {
                Task { await startInstall() }
            } label: {
                HStack {
                    if preparing { ProgressView() }
                    Label(preferences.tr("Cài đặt và khởi động", "Install and boot"), systemImage: "play.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .disabled(isBusy || (isoURL == nil && existingPrimary?.hasInstaller != true) || existingPrimary?.installed == true)
            if !vms.busyMessage.isEmpty {
                HStack { ProgressView(); Text(vms.busyMessage).font(.system(size: 12)).foregroundColor(.secondary) }
            }
            if !vms.lastError.isEmpty {
                Text(vms.lastError).font(.system(size: 12)).foregroundColor(.orange)
            }
        }
    }

    private var progressSection: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                switch setup.phase {
                case .done:
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                case .failed:
                    Image(systemName: "xmark.octagon.fill").foregroundColor(.red)
                case .needsRelaunch:
                    Image(systemName: "arrow.clockwise.circle.fill").foregroundColor(.orange)
                default:
                    ProgressView()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(setup.step).font(.system(size: 13))
                    if setup.phase.isWorking, !vms.busyMessage.isEmpty {
                        Text(vms.busyMessage).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                }
            }
            if setup.phase.isWorking {
                Button(preferences.tr("Huỷ", "Cancel"), role: .destructive) { setup.cancel() }
            }
            if case .failed = setup.phase, existingPrimary?.installed != true {
                if QEMUEngine.shared.requiresRelaunch {
                    Text(preferences.tr("QEMU đã thoát trong phiên này: hãy vuốt tắt hẳn Cityiscoding rồi mở lại, sau đó bấm Cài đặt và khởi động. Cityiscoding đã tự chỉnh cấu hình theo lỗi trên.",
                                        "QEMU exited in this session: swipe Cityiscoding away, reopen it, then tap Install and boot. Cityiscoding already adjusted the settings for the error above."))
                        .font(.system(size: 12)).foregroundColor(.orange)
                } else {
                    Button(preferences.tr("Thử lại", "Retry")) { Task { await startInstall() } }
                        .disabled(isBusy)
                }
            }
            if !vms.lastExitDetail.isEmpty {
                Button {
                    UIPasteboard.general.string = vms.lastExitDetail
                } label: {
                    Label(preferences.tr("Sao chép lỗi QEMU (log đầy đủ: Tệp → Cityiscoding → VMs → qemu-last.log)",
                                         "Copy the QEMU error (full log: Files → Cityiscoding → VMs → qemu-last.log)"), systemImage: "doc.on.doc")
                        .font(.system(size: 12))
                }
            }
        } header: {
            Text(preferences.tr("Tiến trình", "Progress"))
        }
    }

    // MARK: - Actions

    private func downloadAlpine() async {
        guard !downloading else { return }
        downloading = true
        defer { downloading = false }
        do {
            let url = try await vms.downloadAlpineISO { note in downloadNote = note }
            isoURL = url
            isoIsDownloaded = true
            if !downloadNote.contains("Dùng lại") && !downloadNote.contains("đã tải") {
                downloadNote = preferences.tr("Đã tải và kiểm tra SHA-256.", "Downloaded and SHA-256 verified.")
            }
        } catch {
            downloadNote = error.localizedDescription
        }
    }

    private func startInstall() async {
        guard !isBusy else { return }
        preparing = true
        defer { preparing = false }
        vms.lastError = ""
        if QEMUEngine.shared.requiresRelaunch {
            vms.lastError = preferences.tr("QEMU đã dừng đột ngột trong phiên này. Hãy đóng hẳn Cityiscoding rồi mở lại để cài tiếp.",
                                           "QEMU stopped abruptly in this session. Close Cityiscoding completely and reopen it to continue.")
            return
        }
        let vm: VirtualMachineConfig
        if let existing = existingPrimary {
            guard !existing.installed else { return }
            // Same VM again (failed / cancelled attempt): fresh disk + chosen ISO, no duplicate "Alpine 2".
            guard let reused = await vms.prepareForReinstall(existing, memoryMB: memoryMB, cpuCount: cpuCount,
                                                             diskSizeGB: diskGB, iso: isoURL) else { return }
            vm = reused
        } else {
            guard let isoURL else {
                vms.lastError = preferences.tr("Hãy tải Alpine hoặc chọn file ISO trước.", "Download Alpine or choose an ISO first.")
                return
            }
            guard let created = await vms.create(name: "Alpine", architecture: .aarch64, memoryMB: memoryMB, cpuCount: cpuCount,
                                                 diskSizeGB: diskGB, iso: isoURL) else { return }
            vms.primaryID = created.id
            vm = created
        }
        setup.install(vm)
    }
}

/// SwiftTerm view showing the VM's serial console; typing goes to the console.
struct VMConsoleView: UIViewRepresentable {
    final class Coordinator: NSObject, TerminalViewDelegate {
        var listener: UUID?

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Array(data)
            Task { @MainActor in VirtualMachineService.shared.sendToConsole(bytes) }
        }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TerminalView {
        let tv = TerminalView(frame: .zero)
        tv.terminalDelegate = context.coordinator
        tv.contentInsetAdjustmentBehavior = .never
        tv.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.nativeBackgroundColor = .black
        tv.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        let service = VirtualMachineService.shared
        let history = service.consoleBuffer
        if !history.isEmpty { tv.feed(byteArray: history[...]) }
        context.coordinator.listener = service.addConsoleListener { [weak tv] bytes in
            tv?.feed(byteArray: bytes[...])
        }
        return tv
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        if let id = coordinator.listener {
            Task { @MainActor in VirtualMachineService.shared.removeConsoleListener(id) }
        }
    }
}

/// Shows the mandatory VM setup over the whole app until the terminal VM is installed and booted.
struct VMSetupGate: ViewModifier {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var vms = VirtualMachineService.shared
    @ObservedObject private var setup = VMGuestSetup.shared
    @State private var skipped = false

    private var presented: Bool {
        guard !skipped, vms.engineStatus.isAvailable else { return false }
        return !vms.primaryInstalled || (setup.phase != .idle && setup.phase != .done)
    }

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { presented }, set: { if !$0 { skipped = true } })) {
            VMSetupView(preferences: preferences, onSkip: { skipped = true })
        }
    }
}
