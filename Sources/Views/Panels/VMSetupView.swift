import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SwiftTerm

/// Mandatory first-run setup of the terminal VM and the "new / reinstall machine" screen. The user first
/// says what the VM is for: a terminal that powers the code editor (Alpine or Debian, installed automatically)
/// or a graphical operating system with its own screen (any ARM64 installer ISO).
struct VMSetupView: View {
    enum Purpose: Equatable {
        case firstRun, addMachine
        case reinstall(VirtualMachineConfig)
    }

    enum Usage: Hashable { case terminal, desktop }

    @ObservedObject var preferences: EditorPreferences
    var purpose: Purpose = .firstRun
    /// Opened from the machine list (not the launch gate), so it can always be closed.
    var embedded = false
    /// Lets the user leave only when the VM cannot work on this device/build (no engine, no JIT, failure).
    var onSkip: () -> Void

    @ObservedObject private var vms = VirtualMachineService.shared
    @ObservedObject private var setup = VMGuestSetup.shared
    @ObservedObject private var jit = JITStatusService.shared

    @State private var usage: Usage = .terminal
    @State private var distroID = LinuxDistro.dietpi.id
    @State private var desktopOS: DesktopVMProfile.GuestOS = .linux
    @State private var isoURL: URL?
    @State private var downloading = false
    @State private var downloadNote = ""
    @State private var showImporter = false
    @State private var memoryMB = VirtualMachineService.recommendedMemoryMB
    @State private var cpuCount = VirtualMachineService.recommendedCPUCount
    @State private var diskGB = VirtualMachineService.recommendedDiskGB(desktop: false)
    @State private var showAdvanced = false
    @State private var preparing = false
    @State private var showConsole = true
    @State private var displayMachine: VirtualMachineConfig?
    @State private var confirmSwitch = false

    private var engineReady: Bool { vms.engineSupports(.aarch64) }
    private var distro: LinuxDistro { LinuxDistro.find(distroID) }
    private var existingPrimary: VirtualMachineConfig? { vms.primary }

    private var reinstalling: VirtualMachineConfig? {
        if case .reinstall(let vm) = purpose { return vm }
        return nil
    }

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
                } else if setup.phase == .idle || setup.phase == .done || isFailed {
                    if purpose == .firstRun, let vm = existingPrimary, vm.installed {
                        resumeSection(vm)
                    } else {
                        if reinstalling == nil { usageSection }
                        if usage == .terminal {
                            distroSection
                            if distro.bootsAlpineISO { isoSection } else { imageSection }
                        } else {
                            desktopSection
                        }
                        configSection
                    }
                    storageSection
                    jitSection
                    startSection
                }
                if setup.phase != .idle {
                    progressSection
                }
                // Every system shows its live console while it sets up or runs (it used to be terminal VMs only).
                if setup.phase != .idle || vms.runState.isActive {
                    Section {
                        if usage == .desktop, let running = vms.runningMachine, running.mode == .desktop {
                            Button {
                                displayMachine = running
                            } label: {
                                Label(preferences.tr("Mở màn hình máy ảo (trình cài đặt đồ hoạ ở đây)", "Open the VM screen (the graphical installer is here)"),
                                      systemImage: "display")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                        Toggle(preferences.tr("Hiện console", "Show console"), isOn: $showConsole)
                        if showConsole {
                            VMConsoleView()
                                .frame(height: 300)
                                .listRowInsets(EdgeInsets())
                        }
                    } footer: {
                        Text(usage == .desktop
                             ? preferences.tr("Console serial: Linux in nhật ký khởi động ở đây; trình cài đặt đồ hoạ và Windows chỉ hiện trên màn hình máy ảo.",
                                              "Serial console: Linux prints its boot log here; graphical installers and Windows only draw on the VM screen.")
                             : preferences.tr("Console serial của máy ảo. Bạn có thể gõ trực tiếp nếu trình cài đặt hỏi thêm.",
                                              "The VM's serial console. You can type here if the installer asks something."))
                    }
                }
                if !embedded, canSkip {
                    Section {
                        Button(preferences.tr("Để sau (chưa có terminal)", "Later (no terminal yet)"), role: .cancel) { onSkip() }
                    } footer: {
                        Text(preferences.tr("Editor vẫn dùng được; terminal, extension và agent chạy lệnh cần máy ảo terminal.",
                                            "The editor still works; the terminal, extensions and agent commands need a terminal VM."))
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if embedded {
                        Button(preferences.tr("Đóng", "Close")) { onSkip() }
                    }
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.isoTypes) { result in
                if case .success(let url) = result { isoURL = url }
            }
            .fullScreenCover(item: $displayMachine) { machine in
                VMDisplayScreen(machine: machine, preferences: preferences) { displayMachine = nil }
            }
            .onAppear {
                if embedded { setup.externalSetupVisible = true }
                jit.refresh()
                prefill()
            }
            .onDisappear {
                if embedded { setup.externalSetupVisible = false }
            }
            .alert(isPresented: $confirmSwitch) {
                Alert(title: Text(preferences.tr("Chuyển máy ảo?", "Switch VM?")),
                      message: Text(preferences.tr("Máy đang chạy sẽ được lưu và tắt. Sau đó đóng hẳn ứng dụng rồi mở lại để tiếp tục cài đặt.", "The running VM will be flushed and stopped. Then close the app completely and reopen it to continue setup.")),
                      primaryButton: .destructive(Text(preferences.tr("Tiếp tục", "Continue"))) { Task { await startInstall() } },
                      secondaryButton: .cancel())
            }
            .onChange(of: distroID) { _ in applyMinimums() }
            .onChange(of: usage) { value in
                isoURL = value == .terminal ? vms.cachedAlpineISO() : nil
                downloadNote = ""
                diskGB = VirtualMachineService.recommendedDiskGB(desktop: value == .desktop)
                // A graphical system needs more memory than a terminal.
                memoryMB = VirtualMachineService.recommendedMemoryMB
                if value == .desktop { memoryMB = min(VirtualMachineService.maximumMemoryMB, memoryMB + 512) }
                applyMinimums()
            }
        }
    }

    private var title: String {
        switch purpose {
        case .firstRun: return preferences.tr("Thiết lập máy ảo", "Set up the VM")
        case .addMachine: return preferences.tr("Thêm máy ảo", "Add a VM")
        case .reinstall(let vm): return preferences.tr("Cài lại \(vm.name)", "Reinstall \(vm.name)")
        }
    }

    private func prefill() {
        if let vm = reinstalling {
            usage = vm.mode == .desktop ? .desktop : .terminal
            distroID = vm.distro
            desktopOS = vm.desktopOS
            memoryMB = min(vm.memoryMB, VirtualMachineService.maximumMemoryMB)
            cpuCount = max(1, vm.cpuCount)
            diskGB = vm.diskSizeGB
        } else if purpose == .firstRun, let vm = existingPrimary, !vm.installed {
            // Keep what the last attempt saved (Cityiscoding lowers RAM after an out-of-memory QEMU exit).
            distroID = vm.distro
            memoryMB = min(vm.memoryMB, VirtualMachineService.maximumMemoryMB)
            cpuCount = max(1, vm.cpuCount)
        }
        if isoURL == nil, usage == .terminal, let cached = vms.cachedAlpineISO() {
            isoURL = cached
            downloadNote = preferences.tr("Dùng lại ISO đã tải trước đó.", "Reusing the ISO downloaded earlier.")
        }
        applyMinimums()
    }

    private func applyMinimums() {
        guard usage == .terminal else { return }
        memoryMB = min(VirtualMachineService.maximumMemoryMB, max(memoryMB, distro.minMemoryMB))
        diskGB = max(diskGB, distro.minDiskGB)
    }

    /// Anything already running: a second tap must not create or start a second VM.
    private var isBusy: Bool {
        preparing || downloading || setup.phase.isWorking || vms.startInFlight
    }

    private var isFailed: Bool {
        if case .failed = setup.phase { return true }
        return false
    }

    private var canSkip: Bool {
        !engineReady || isFailed || setup.phase == .needsRelaunch || usage == .desktop
            || (!jit.isEnabled && !vms.interpreterAvailable() && !setup.phase.isWorking)
    }

    private static var isoTypes: [UTType] {
        [UTType(filenameExtension: "iso"), UTType(filenameExtension: "img"), .diskImage, .data].compactMap { $0 }
    }

    // MARK: - Sections

    private var intro: some View {
        Section {
            if let vm = reinstalling {
                Label(preferences.tr("Cài lại sẽ xoá ổ đĩa của “\(vm.name)” (gói đã cài). Thư mục Cityiscoding/root và dự án được giữ nguyên.",
                                     "Reinstalling erases “\(vm.name)”'s disk (installed packages). Cityiscoding/root and your projects are kept."),
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13))
                    .foregroundColor(.orange)
            } else {
                Text(preferences.tr(
                    "Máy ảo QEMU chạy từ ổ đĩa ảo trên iPhone (thư mục ẩn .VMs trong Cityiscoding). Mọi gói và file còn nguyên sau khi tắt app.",
                    "QEMU virtual machines run from a virtual disk on the iPhone (the hidden .VMs folder inside Cityiscoding). Packages and files survive closing the app."
                ))
                .font(.system(size: 13))
            }
        }
    }

    private var usageSection: some View {
        Section {
            Picker(preferences.tr("Mục đích", "Use"), selection: $usage) {
                Text(preferences.tr("Terminal cho code", "Terminal for code")).tag(Usage.terminal)
                Text(preferences.tr("Hệ điều hành đồ hoạ", "Graphical OS")).tag(Usage.desktop)
            }
            .pickerStyle(.segmented)
        } footer: {
            Text(usage == .terminal
                 ? preferences.tr("Giống terminal trong VS Code: chạy code, cài thư viện, extension và agent. Cài đặt tự động.",
                                  "Like the VS Code terminal: run code, install libraries, extensions and the agent. Installed automatically.")
                 : preferences.tr("Máy ảo có màn hình, chuột và bàn phím, cho Windows ARM64 hoặc Linux có giao diện. Chậm hơn máy thật nhiều lần.",
                                  "A VM with a screen, mouse and keyboard, for Windows ARM64 or Linux desktops. Far slower than real hardware."))
        }
    }

    private var distroSection: some View {
        Section {
            // A machine being reinstalled keeps its old system in the list.
            ForEach(LinuxDistro.selectable + (LinuxDistro.selectable.contains(distro) ? [] : [distro])) { item in
                Button {
                    distroID = item.id
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: item.id == distroID ? "largecircle.fill.circle" : "circle")
                            .foregroundColor(item.id == distroID ? .accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(item.name).font(.system(size: 14, weight: .semibold)).foregroundColor(.primary)
                                Text(item.packageManager).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                                Spacer()
                                if vms.cachedCloudImage(item) != nil {
                                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.system(size: 12))
                                } else {
                                    Text("\(item.downloadMB) MB").font(.system(size: 11)).foregroundColor(.secondary)
                                }
                            }
                            Text(preferences.tr(item.viSummary, item.enSummary))
                                .font(.system(size: 11.5)).foregroundColor(.secondary)
                        }
                    }
                }
                .disabled(isBusy)
            }
        } header: {
            Text(preferences.tr("1. Bản Linux", "1. Linux"))
        } footer: {
            Text(preferences.tr("Tất cả là bản ARM64 chính thức, kiểm tra mã băm rồi tự cài và tự cấu hình qua mạng. Ubuntu Mini ISO và TurnKey Core không có ở đây vì chỉ phát hành cho máy x86 (amd64). Trên Debian, lệnh apk cũng chạy được.",
                                "Official ARM64 builds are verified and installed automatically. Alpine uses apk, not native apt; Debian provides apt and is recommended for a light desktop."))
        }
    }

    private var isoSection: some View {
        Section {
            Button {
                Task { await downloadAlpine() }
            } label: {
                Label(preferences.tr("Tải Alpine Linux (virt, aarch64)", "Download Alpine Linux (virt, aarch64)"),
                      systemImage: "arrow.down.circle")
            }
            .disabled(downloading)
            Button {
                showImporter = true
            } label: {
                Label(preferences.tr("Chọn file ISO Alpine từ Tệp…", "Choose an Alpine ISO from Files…"), systemImage: "opticaldisc")
            }
            .disabled(downloading)
            downloadStatus
        } footer: {
            Text(preferences.tr("Bỏ trống cũng được: bấm Cài đặt sẽ tự tải.", "Optional: Install downloads it when empty."))
        }
    }

    /// Download-ahead for every system that is not the Alpine ISO (DietPi, Debian / Ubuntu images, the netboot ISO):
    /// the same verified download Install would do, so setup can start offline later.
    private var imageSection: some View {
        Section {
            if distro.usesDiskImage, vms.cachedCloudImage(distro) != nil {
                Label(preferences.tr("\(distro.shortName): đã tải sẵn, mã băm khớp", "\(distro.shortName): downloaded, checksum verified"),
                      systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(.green)
            } else {
                Button {
                    Task { await downloadSelectedImage() }
                } label: {
                    Label(preferences.tr("Tải trước \(distro.shortName) (\(distro.downloadMB) MB)", "Download \(distro.shortName) now (\(distro.downloadMB) MB)"),
                          systemImage: "arrow.down.circle")
                }
                .disabled(downloading || isBusy)
            }
            if downloading || !downloadNote.isEmpty {
                HStack {
                    if downloading { ProgressView() }
                    Text(downloadNote).font(.system(size: 12)).foregroundColor(.secondary)
                }
            }
            if let source = URL(string: distro.baseURL), let host = source.host {
                Link(destination: source) {
                    Label(preferences.tr("Nguồn chính thức: \(host)", "Official source: \(host)"), systemImage: "link")
                        .font(.system(size: 12))
                }
            }
        } header: {
            Text(preferences.tr("Tải về", "Download"))
        } footer: {
            Text(preferences.tr("Tải từ máy chủ chính thức, kiểm tra mã băm rồi giữ lại; Cài đặt sẽ dùng bản đã tải. Bỏ qua cũng được: Cài đặt tự tải.",
                                "Downloaded from the official server, checksum-verified and kept; Install uses it. Optional: Install downloads it when missing."))
        }
    }

    @ViewBuilder
    private var downloadStatus: some View {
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
    }

    private var desktopSection: some View {
        Section {
            Picker(preferences.tr("Hệ điều hành", "Operating system"), selection: $desktopOS) {
                ForEach(DesktopVMProfile.GuestOS.allCases) { Text($0.title).tag($0) }
            }
            Button {
                showImporter = true
            } label: {
                Label(preferences.tr("Chọn file ISO cài đặt (ARM64)…", "Choose an installer ISO (ARM64)…"), systemImage: "opticaldisc")
            }
            .disabled(downloading)
            if desktopOS == .windows {
                // Microsoft makes a fresh, expiring ISO link for every visit: open its official page, not a fixed file.
                Link(destination: URL(string: "https://www.microsoft.com/software-download/windows11arm64")!) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(preferences.tr("Tải Windows 11 ARM64 chính thức (microsoft.com)", "Get Windows 11 ARM64 from microsoft.com"),
                              systemImage: "arrow.down.circle.fill")
                        Text(preferences.tr("Mở Safari: chọn bản, ngôn ngữ, tải ISO (~5 GB) về Tệp, rồi bấm “Chọn file ISO” ở trên.",
                                            "Opens Safari: pick the edition and language, save the ISO (~5 GB) to Files, then use “Choose an installer ISO” above."))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                Text(preferences.tr("Windows 11 yêu cầu tối thiểu 4 GiB RAM và 64 GB ổ đĩa; không đảm bảo chạy được trên iPhone. Các bản Windows Lite không chính thức có thể là x86 hoặc ARM64; chưa xác minh tương thích và có thể chứa mã độc. Engine chỉ chạy ARM64.",
                                    "Windows 11 requires at least 4 GiB RAM and 64 GB storage; operation on iPhone is not guaranteed. Unofficial Windows Lite images may be x86 or ARM64; compatibility is unverified and modified images may contain malware. The engine runs ARM64 only."))
                    .font(.system(size: 11)).foregroundColor(.orange)
            }
            if desktopOS == .linux {
                Button {
                    Task { await downloadAlpineStandard() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(preferences.tr("Tải Alpine standard (~395 MB) — nhẹ nhất", "Download Alpine standard (~395 MB) — lightest"),
                              systemImage: "arrow.down.circle.fill")
                        Text(preferences.tr("Cài xong, chọn menu ⌘ › “giao diện siêu nhẹ IceWM” (nhẹ nhất) hoặc “XFCE” (đầy đủ hơn).",
                                            "After installing, use ⌘ › “ultra-light IceWM desktop” (lightest) or “XFCE” (fuller)."))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                .disabled(downloading)
                Button {
                    Task { await downloadDebianNetinst() }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(preferences.tr("Tải Debian netinst arm64 (~700 MB)", "Download Debian netinst arm64 (~700 MB)"),
                              systemImage: "arrow.down.circle")
                        Text(preferences.tr("Khi trình cài hỏi, chọn LXQt hoặc Xfce (nhẹ hơn GNOME nhiều).",
                                            "Pick LXQt or Xfce when the installer asks (far lighter than GNOME)."))
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                .disabled(downloading)
            }
            downloadStatus
        } header: {
            Text(preferences.tr("1. Đĩa cài đặt", "1. Installer"))
        } footer: {
            Text(desktopOS == .windows
                 ? preferences.tr(
                    "Cần ISO Windows 11/10 bản ARM64 (tải từ microsoft.com). Nếu báo máy không đủ yêu cầu: bấm Shift+F10 rồi chọn “Bỏ kiểm tra TPM” trong menu ⌘. Windows chạy giả lập nên rất chậm; macOS thì không chạy được (cần ảo hoá phần cứng Apple).",
                    "Needs a Windows 11/10 ARM64 ISO (from microsoft.com). If setup says the PC is unsupported: Shift+F10, then “Skip TPM checks” in the ⌘ menu. Emulated Windows is very slow; macOS cannot run at all (it needs Apple hardware virtualization).")
                 : preferences.tr(
                    "Tải sẵn ở trên (kiểm tra mã băm, lưu lại để dùng lần sau) hoặc chọn ISO arm64/aarch64 của bạn. Máy ảo chạy giả lập nên giao diện nặng như GNOME sẽ rất chậm. macOS không chạy được (cần ảo hoá phần cứng Apple).",
                    "Download one above (checksum-verified, kept for next time) or pick your own arm64/aarch64 ISO. The VM is emulated, so heavy desktops like GNOME are very slow. macOS cannot run (it needs Apple hardware virtualization)."))
        }
    }

    /// Picked for this iPhone; nothing to set. The steppers stay available, folded away.
    private var configSection: some View {
        Section {
            Label(preferences.tr("RAM \(memoryMB) MB · CPU \(cpuCount) · Ổ đĩa \(diskGB) GB",
                                 "RAM \(memoryMB) MB · CPU \(cpuCount) · Disk \(diskGB) GB"),
                  systemImage: "wand.and.stars")
                .font(.system(size: 13.5, weight: .semibold))
            DisclosureGroup(preferences.tr("Tuỳ chỉnh nâng cao", "Advanced"), isExpanded: $showAdvanced) {
                Stepper(value: $memoryMB, in: 256...VirtualMachineService.maximumMemoryMB, step: 256) {
                    Text(verbatim: "RAM: \(memoryMB) MB")
                }
                Stepper(value: $cpuCount, in: 1...max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))) {
                    Text(verbatim: "CPU: \(cpuCount)")
                }
                Stepper(value: $diskGB, in: 4...256, step: 4) {
                    Text(verbatim: preferences.tr("Ổ đĩa: \(diskGB) GB", "Disk: \(diskGB) GB"))
                }
            }
            .font(.system(size: 13))
        } header: {
            Text(preferences.tr("2. Cấu hình (tự động)", "2. Configuration (automatic)"))
        } footer: {
            Text(preferences.tr(
                "Tự chọn theo máy này (\(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) RAM, \(ProcessInfo.processInfo.activeProcessorCount) nhân), chừa lại tài nguyên cho iOS và app để không khựng. Ổ đĩa thưa: chỉ chiếm chỗ khi ghi.",
                "Picked for this device (\(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)) RAM, \(ProcessInfo.processInfo.activeProcessorCount) cores), leaving room for iOS and the app. The disk is sparse: it uses space only when written."
            ))
        }
    }

    /// Virtual disks always live in the app's own folder; a folder chosen in an earlier build can be moved back.
    private var storageSection: some View {
        Section {
            Label(vms.storageDisplayName, systemImage: vms.usesCustomStorage ? "folder.badge.gearshape" : "folder")
                .font(.system(size: 13, weight: .semibold))
            if vms.usesCustomStorage {
                Button {
                    Task { await vms.setStorageFolder(nil, moveExisting: true) }
                } label: {
                    Label(preferences.tr("Chuyển về thư mục \(AppBrand.name)", "Move to the \(AppBrand.name) folder"), systemImage: "arrow.uturn.backward")
                }
                .disabled(vms.runState.isActive || vms.relocating)
            }
            if vms.relocating { ProgressView() }
            if !vms.storageNote.isEmpty {
                Text(vms.storageNote).font(.system(size: 12)).foregroundColor(.secondary)
            }
        } header: {
            Text(preferences.tr("Thư mục lưu", "Storage"))
        } footer: {
            Text(preferences.tr(
                "Tự động lưu trong Tệp › Trên iPhone › \(AppBrand.name): root (= /root, mỗi dự án / repo là một thư mục), home (= /home), var/www, srv — sửa hai chiều. Ổ đĩa ảo nằm trong thư mục ẩn .VMs. /etc, /usr, /var/lib ở trong ổ đĩa ảo vì iOS không giữ được quyền sở hữu của Linux (etc, opt, usr/local, var/log được sao một chiều sang đây mỗi 10 phút).",
                "Saved automatically in Files › On My iPhone › \(AppBrand.name): root (= /root, every project / repo is a folder), home, var/www, srv — shared both ways. Virtual disks are in the hidden .VMs folder. /etc, /usr and /var/lib stay inside the disk because iOS cannot keep Linux ownership (etc, opt, usr/local and var/log are copied here one way every 10 minutes)."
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
            // iOS 26 (TXM): once JIT is on, each VM start asks StikDebug / StosDebug by itself.
            if !jit.isEnabled {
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
                    "Có JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU dịch mã máy ảo sang mã máy thật nên nhanh nhất. Không có JIT, Cityiscoding chạy cùng máy ảo bằng trình thông dịch QEMU (TCI): cài đặt và khởi động lâu hơn, lệnh nặng (apk, npm, biên dịch) chậm hơn nhiều lần, nhưng gõ lệnh thường vẫn dùng được. Ổ đĩa giữ nguyên, nên bật JIT sau này chỉ làm máy ảo nhanh hơn. Khi không JIT, bộ công cụ lập trình vẫn tự cài nền ngay khi có mạng nhưng ở mức ưu tiên thấp nhất, nên terminal vẫn gõ được.",
                    "With JIT (StikDebug, StosDebug, SideStore, AltStore, TrollStore) QEMU translates guest code to real machine code, the fastest mode. Without JIT, Cityiscoding runs the same VM with QEMU's interpreter (TCI): setup and boot take longer and heavy commands (apk, npm, compilers) are several times slower, but everyday shell use works. The disk stays the same, so enabling JIT later only makes the VM faster. Without JIT, toolchains are not installed in the background (install them from the terminal menu).")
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

    private var startDisabled: Bool {
        if isBusy { return true }
        if purpose == .firstRun, existingPrimary?.installed == true { return true }
        return usage == .desktop && isoURL == nil && reinstalling?.hasInstaller != true
    }

    private var startSection: some View {
        Section {
            Button {
                if vms.runState.isActive { confirmSwitch = true } else { Task { await startInstall() } }
            } label: {
                HStack {
                    if preparing { ProgressView() }
                    Label(usage == .desktop ? preferences.tr("Tạo và mở màn hình", "Create and open the screen")
                          : preferences.tr("Cài đặt và khởi động", "Install and boot"), systemImage: "play.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .disabled(startDisabled)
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
                    if setup.phase.isWorking, let started = setup.startedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(preferences.tr("Đã chờ \(Int(context.date.timeIntervalSince(started))) giây · Hoạt động cuối cách đây \(Int(context.date.timeIntervalSince(setup.lastActivityAt ?? started))) giây", "Elapsed: \(Int(context.date.timeIntervalSince(started)))s · Last activity: \(Int(context.date.timeIntervalSince(setup.lastActivityAt ?? started)))s ago"))
                                .font(.system(size: 12)).foregroundColor(.secondary)
                        }
                    }
                    Text(setup.step).font(.system(size: 13))
                    if setup.phase.isWorking, !vms.busyMessage.isEmpty {
                        Text(vms.busyMessage).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    if !setup.hooksNote.isEmpty {
                        Text(setup.hooksNote).font(.system(size: 12)).foregroundColor(.orange)
                            .textSelection(.enabled)
                    }
                }
            }
            if setup.phase.isWorking {
                Button(preferences.tr("Huỷ", "Cancel"), role: .destructive) { setup.cancel() }
            }
            if case .failed = setup.phase {
                if QEMUEngine.shared.requiresRelaunch {
                    Text(preferences.tr("QEMU đã thoát trong phiên này: hãy vuốt tắt hẳn Cityiscoding rồi mở lại, sau đó bấm Cài đặt và khởi động. Cityiscoding đã tự chỉnh cấu hình theo lỗi trên.",
                                        "QEMU exited in this session: swipe Cityiscoding away, reopen it, then tap Install and boot. Cityiscoding already adjusted the settings for the error above."))
                        .font(.system(size: 12)).foregroundColor(.orange)
                } else {
                    Button(preferences.tr("Thử lại, giữ ổ đĩa", "Retry, keep disk")) {
                        if let vm = vms.primary, vm.mode == .terminal {
                            if vm.installed { setup.finishFromDisk(vm) } else { setup.install(vm) }
                        }
                    }
                        .disabled(isBusy)
                }
            }
            if !vms.lastExitDetail.isEmpty {
                Button {
                    UIPasteboard.general.string = vms.lastExitDetail
                } label: {
                    Label(preferences.tr("Sao chép lỗi QEMU (log đầy đủ: Cityiscoding/.VMs/qemu-last.log)",
                                         "Copy the QEMU error (full log: Cityiscoding/.VMs/qemu-last.log)"), systemImage: "doc.on.doc")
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
            isoURL = try await vms.downloadAlpineISO { note in downloadNote = note }
            downloadNote = preferences.tr("Đã tải và kiểm tra mã băm.", "Downloaded and verified.")
        } catch {
            downloadNote = error.localizedDescription
        }
    }

    private func downloadSelectedImage() async {
        guard !downloading else { return }
        let chosen = distro
        downloading = true
        defer { downloading = false }
        do {
            if chosen.usesDiskImage {
                _ = try await vms.downloadCloudImage(chosen) { note in downloadNote = note }
            } else if chosen.kind == .netInstaller {
                _ = try await vms.downloadDebianNetbootISO { note in downloadNote = note }
            }
            downloadNote = preferences.tr("Đã tải và kiểm tra mã băm.", "Downloaded and verified.")
        } catch {
            downloadNote = error.localizedDescription
        }
    }

    private func downloadAlpineStandard() async {
        guard !downloading else { return }
        downloading = true
        defer { downloading = false }
        do {
            isoURL = try await vms.downloadAlpineStandardISO { note in downloadNote = note }
            downloadNote = preferences.tr("Đã tải và kiểm tra mã băm.", "Downloaded and verified.")
        } catch {
            downloadNote = error.localizedDescription
        }
    }

    private func downloadDebianNetinst() async {
        guard !downloading else { return }
        downloading = true
        defer { downloading = false }
        do {
            isoURL = try await vms.downloadDebianNetinstISO { note in downloadNote = note }
            downloadNote = preferences.tr("Đã tải và kiểm tra mã băm.", "Downloaded and verified.")
        } catch {
            downloadNote = error.localizedDescription
        }
    }

    /// Only one VM runs per QEMU instance: switching machines shuts the running one down cleanly first.
    private func stopRunningMachine() async -> Bool {
        guard vms.runState.isActive else { return true }
        await vms.flushGuest()
        await vms.stop()
        let stopped = await vms.waitForExit(timeout: 60)
        if !stopped {
            vms.lastError = preferences.tr("Không tắt gọn được máy ảo đang chạy. Hãy đóng hẳn Cityiscoding rồi mở lại.",
                                           "The running VM did not stop cleanly. Close Cityiscoding completely and reopen it.")
            return false
        }
        return true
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
        if let existing = reinstalling ?? (purpose == .firstRun ? existingPrimary : nil), vms.runState.isActive, vms.runningID == existing.id {
            vms.lastError = preferences.tr("Không thể cài lại ổ đĩa đang chạy. Hãy tắt máy, đóng hẳn ứng dụng và mở lại rồi cài lại.", "Cannot reinstall a running disk. Stop the VM, close the app completely and reopen it before reinstalling.")
            return
        }
        if usage == .desktop {
            await startDesktop()
        } else {
            await startTerminal()
        }
    }

    private func startTerminal() async {
        let chosen = distro
        var image: URL?
        var iso = isoURL
        downloading = true
        do {
            if chosen.usesDiskImage {
                image = try await vms.downloadCloudImage(chosen) { note in downloadNote = note }
                iso = nil
            } else if chosen.kind == .netInstaller {
                // Never an ISO picked for Alpine.
                iso = try await vms.downloadDebianNetbootISO { note in downloadNote = note }
            } else if iso == nil {
                iso = try await vms.downloadAlpineISO { note in downloadNote = note }
            }
        } catch {
            downloading = false
            vms.lastError = error.localizedDescription
            return
        }
        downloading = false
        let target: VirtualMachineConfig?
        if let existing = reinstalling ?? (purpose == .firstRun ? existingPrimary : nil), existing.mode == .terminal {
            // The same machine again (reinstall, or a failed first attempt): fresh disk, no duplicate.
            var machine = existing
            // A machine still carrying its old distribution's default name takes the new one.
            if existing.distro != chosen.id, existing.name == existing.linuxDistro.shortName, vms.rename(existing, to: chosen.shortName) {
                machine = vms.machines.first { $0.id == existing.id } ?? existing
            }
            target = await vms.prepareForReinstall(machine, memoryMB: memoryMB, cpuCount: cpuCount, diskSizeGB: diskGB,
                                                   iso: iso, distro: chosen.id, cloudImage: image)
        } else {
            target = await vms.create(name: chosen.shortName, architecture: .aarch64, memoryMB: memoryMB, cpuCount: cpuCount,
                                      diskSizeGB: diskGB, iso: chosen.usesDiskImage ? nil : iso,
                                      distro: chosen.id, cloudImage: image)
        }
        guard let vm = target else { return }
        if vms.runState.isActive {
            guard VMOpenRequest(target: vm.id, action: .install).save() else { vms.lastError = "Could not save the VM request."; return }
            AlpineTerminalManager.shared.closeForMachineSwitch()
            guard await stopRunningMachine() else { return }
            vms.lastError = preferences.tr("Đóng hẳn ứng dụng rồi mở lại để tiếp tục cài đặt.", "Close the app completely and reopen it to continue installation.")
            return
        }
        AlpineTerminalManager.shared.closeForMachineSwitch()
        vms.primaryID = vm.id
        setup.install(vm)
    }

    private func startDesktop() async {
        let target: VirtualMachineConfig?
        if let existing = reinstalling {
            target = await vms.prepareForReinstall(existing, memoryMB: memoryMB, cpuCount: cpuCount, diskSizeGB: diskGB, iso: isoURL)
        } else {
            guard let isoURL else { return }
            target = await vms.create(name: desktopOS == .windows ? "Windows" : "Linux Desktop", architecture: .aarch64,
                                      memoryMB: memoryMB, cpuCount: cpuCount, diskSizeGB: diskGB, iso: isoURL,
                                      mode: .desktop, desktopOS: desktopOS)
        }
        guard let vm = target else { return }
        if vms.runState.isActive {
            guard VMOpenRequest(target: vm.id, action: .desktop).save() else { vms.lastError = "Could not save the VM request."; return }
            AlpineTerminalManager.shared.closeForMachineSwitch()
            guard await stopRunningMachine() else { return }
            vms.lastError = preferences.tr("Đóng hẳn ứng dụng rồi mở lại để tiếp tục cài đặt.", "Close the app completely and reopen it to continue installation.")
            return
        }
        do {
            try await vms.start(vm, bootInstaller: true)
            displayMachine = vm
        } catch {
            vms.lastError = error.localizedDescription
        }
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
        // The newest 128 KB are enough on screen; parsing all 512 KB kept the main thread busy when the view appeared.
        let history = service.consoleBuffer.suffix(128 * 1024)
        if !history.isEmpty { tv.feed(byteArray: history) }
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
        guard !skipped, !setup.externalSetupVisible, vms.engineStatus.isAvailable else { return false }
        if VMOpenRequest.load()?.action == .desktop || vms.runningMachine?.mode == .desktop { return false }
        // Someone who only set up graphical VMs is not forced to install a terminal VM.
        if vms.primary == nil, vms.machines.contains(where: { $0.mode == .desktop }) { return false }
        return !vms.primaryInstalled || (setup.phase != .idle && setup.phase != .done)
    }

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { presented }, set: { if !$0 { skipped = true } })) {
            VMSetupView(preferences: preferences, onSkip: { skipped = true })
        }
    }
}
