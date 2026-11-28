import SwiftUI
import UniformTypeIdentifiers

/// QEMU virtual machines: the terminal VM (installed by the first-run setup) and any extra VMs, each with its own
/// disk on the iPhone. Start / stop, serial console, QEMU command line.
struct VirtualMachinesSheet: View {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showCreate = false
    @State private var showSetup = false
    @State private var pendingDelete: VirtualMachineConfig?

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    engineBanner
                } footer: {
                    Text(preferences.tr(
                        "Terminal của Cityiscoding là máy ảo QEMU (giống UTM) có ổ đĩa riêng lưu trên iPhone (Tệp → Cityiscoding → VMs). Máy ảo đánh dấu “terminal” được dùng cho các tab terminal, extension và lệnh của agent. Cần JIT.",
                        "Cityiscoding's terminal is a QEMU VM (like UTM) with its own disk on the iPhone (Files → Cityiscoding → VMs). The VM marked “terminal” runs the terminal tabs, extensions and agent commands. JIT is required."
                    ))
                }

                Section(preferences.tr("Máy ảo (\(service.machines.count))", "Virtual machines (\(service.machines.count))")) {
                    if service.machines.isEmpty {
                        Text(preferences.tr("Chưa có máy ảo. Bấm “Tạo máy ảo” và chọn file ISO (ví dụ alpine-virt-x86_64.iso).",
                                            "No VM yet. Tap “New VM” and pick an ISO (e.g. alpine-virt-x86_64.iso)."))
                            .font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    ForEach(service.machines) { vm in
                        NavigationLink {
                            VirtualMachineDetail(vm: vm, preferences: preferences)
                        } label: {
                            machineRow(vm)
                        }
                    }
                    .onDelete { offsets in
                        if let first = offsets.first { pendingDelete = service.machines[first] }
                    }
                    Button {
                        showCreate = true
                    } label: {
                        Label(preferences.tr("Tạo máy ảo…", "New VM…"), systemImage: "plus.circle")
                    }
                    Button {
                        showSetup = true
                    } label: {
                        Label(preferences.tr("Thiết lập máy ảo terminal…", "Set up the terminal VM…"), systemImage: "terminal")
                    }
                    if !service.busyMessage.isEmpty {
                        HStack { ProgressView(); Text(service.busyMessage).font(.system(size: 12)) }
                    }
                    if !service.lastError.isEmpty {
                        Text(service.lastError).font(.system(size: 12)).foregroundColor(.orange)
                    }
                }
            }
            .navigationTitle(preferences.tr("Máy ảo QEMU (thử nghiệm)", "QEMU VMs (experimental)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showCreate) {
                VirtualMachineCreateSheet(preferences: preferences)
            }
            .sheet(isPresented: $showSetup) {
                VMSetupView(preferences: preferences, onSkip: { showSetup = false })
            }
            .alert(item: $pendingDelete) { vm in
                Alert(title: Text(preferences.tr("Xoá \(vm.name)?", "Delete \(vm.name)?")),
                      message: Text(preferences.tr("Ổ đĩa và ISO của máy ảo sẽ bị xoá vĩnh viễn.", "The VM's disk and ISO are deleted permanently.")),
                      primaryButton: .destructive(Text(preferences.tr("Xoá", "Delete"))) { service.delete(vm) },
                      secondaryButton: .cancel())
            }
            .onAppear { service.reload() }
        }
    }

    @ViewBuilder
    private var engineBanner: some View {
        switch service.engineStatus {
        case .missing:
            Label(preferences.tr("Bản build này không kèm engine QEMU.",
                                 "This build does not include the QEMU engine."),
                  systemImage: "shippingbox")
                .font(.system(size: 12.5))
                .foregroundColor(.orange)
        case .bundled(let targets):
            Label("QEMU: " + targets.joined(separator: ", "), systemImage: "checkmark.seal.fill")
                .font(.system(size: 12.5)).foregroundColor(.green)
        }
        Label(jit.isEnabled ? preferences.tr("JIT đang bật", "JIT is on") : preferences.tr("JIT đang tắt — QEMU sẽ rất chậm", "JIT is off — QEMU would be very slow"),
              systemImage: jit.isEnabled ? "bolt.fill" : "bolt.slash")
            .font(.system(size: 12))
            .foregroundColor(jit.isEnabled ? .green : .secondary)
    }

    private func machineRow(_ vm: VirtualMachineConfig) -> some View {
        let usage = service.diskUsage(vm)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(vm.name).font(.system(size: 14, weight: .semibold))
                if service.primaryID == vm.id {
                    Text("terminal").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.2)).cornerRadius(4)
                }
                if service.runningID == vm.id {
                    Image(systemName: "play.circle.fill").foregroundColor(.green).font(.system(size: 12))
                }
            }
            Text(verbatim: "\(vm.architecture.title) · \(vm.memoryMB) MB RAM · \(vm.cpuCount) CPU")
                .font(.system(size: 11.5)).foregroundColor(.secondary)
            Text(verbatim: "Disk \(ByteCountFormatter.string(fromByteCount: usage.allocated, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: usage.virtual, countStyle: .file))"
                 + (vm.hasInstaller ? " · ISO: \(vm.installerName ?? "installer.iso")" : ""))
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
    }
}

private struct VirtualMachineCreateSheet: View {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name = "Alpine"
    @State private var architecture: VirtualMachineConfig.Architecture = .x86_64
    @State private var memoryMB = 1024
    @State private var cpuCount = 2
    @State private var diskSizeGB = 8
    @State private var iso: URL?
    @State private var showImporter = false
    @State private var creating = false

    private static var isoTypes: [UTType] {
        [UTType(filenameExtension: "iso"), UTType(filenameExtension: "img"), .diskImage, .data].compactMap { $0 }
    }

    var body: some View {
        CompatibleNavigationContainer {
            Form {
                Section(preferences.tr("Máy ảo", "Machine")) {
                    TextField(preferences.tr("Tên", "Name"), text: $name)
                    Picker(preferences.tr("Kiến trúc", "Architecture"), selection: $architecture) {
                        ForEach(VirtualMachineConfig.Architecture.allCases) { Text($0.title).tag($0) }
                    }
                    Stepper(value: $memoryMB, in: 256...4096, step: 256) {
                        Text(verbatim: "RAM: \(memoryMB) MB")
                    }
                    Stepper(value: $cpuCount, in: 1...4) {
                        Text(verbatim: "CPU: \(cpuCount)")
                    }
                    Stepper(value: $diskSizeGB, in: 1...128) {
                        Text(verbatim: preferences.tr("Ổ đĩa: \(diskSizeGB) GB (thưa — chỉ chiếm chỗ khi ghi)", "Disk: \(diskSizeGB) GB (sparse — uses space only when written)"))
                    }
                }
                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label(iso?.lastPathComponent ?? preferences.tr("Chọn file ISO từ Tệp…", "Choose an ISO from Files…"), systemImage: "opticaldisc")
                    }
                } header: {
                    Text(preferences.tr("Đĩa cài đặt", "Installer"))
                } footer: {
                    Text(preferences.tr(
                        "Với Alpine nên dùng bản “virt” (alpine-virt-…-x86_64.iso hoặc -aarch64.iso): nó xuất console ra cổng serial mà Cityiscoding hiển thị như một terminal.",
                        "For Alpine use the “virt” image (alpine-virt-…-x86_64.iso or -aarch64.iso): it puts the console on the serial port, which Cityiscoding shows as a terminal."
                    ))
                }
                if !service.lastError.isEmpty {
                    Text(service.lastError).foregroundColor(.orange).font(.system(size: 12))
                }
            }
            .navigationTitle(preferences.tr("Tạo máy ảo", "New VM"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(preferences.tr("Hủy", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView()
                    } else {
                        Button(preferences.tr("Tạo", "Create")) {
                            creating = true
                            Task {
                                let created = await service.create(name: name, architecture: architecture, memoryMB: memoryMB,
                                                                   cpuCount: cpuCount, diskSizeGB: diskSizeGB, iso: iso)
                                creating = false
                                if created != nil { dismiss() }
                            }
                        }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.isoTypes) { result in
                if case .success(let url) = result {
                    iso = url
                    let lower = url.lastPathComponent.lowercased()
                    if lower.contains("aarch64") || lower.contains("arm64") { architecture = .aarch64 }
                    if lower.contains("x86_64") || lower.contains("amd64") { architecture = .x86_64 }
                }
            }
        }
    }
}

private struct VirtualMachineDetail: View {
    let vm: VirtualMachineConfig
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared
    @State private var copied = false

    var body: some View {
        List {
            Section {
                if service.runningID == vm.id {
                    Button(role: .destructive) {
                        Task { await service.stop() }
                    } label: {
                        Label(preferences.tr("Tắt máy ảo", "Shut down"), systemImage: "stop.fill")
                    }
                } else {
                    Button {
                        Task {
                            do {
                                try await service.start(vm, bootInstaller: !vm.installed)
                            } catch {
                                service.lastError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label(preferences.tr("Khởi động", "Start"), systemImage: "play.fill")
                    }
                    .disabled(!service.engineSupports(vm.architecture) || service.runState.isActive || service.startInFlight)
                    if !service.busyMessage.isEmpty {
                        Text(service.busyMessage).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                }
                if !service.lastError.isEmpty {
                    Text(service.lastError).font(.system(size: 12)).foregroundColor(.orange)
                }
                if case .failed(let reason) = service.runState {
                    Text(reason).font(.system(size: 11, design: .monospaced)).foregroundColor(.red)
                }
                if service.primaryID != vm.id {
                    Button(preferences.tr("Dùng làm máy ảo terminal", "Use as the terminal VM")) {
                        service.primaryID = vm.id
                    }
                }
                Toggle(preferences.tr("Hệ thống đã cài trên ổ đĩa", "System installed on the disk"), isOn: Binding(
                    get: { service.machines.first { $0.id == vm.id }?.installed ?? vm.installed },
                    set: { value in
                        if var current = service.machines.first(where: { $0.id == vm.id }) {
                            current.installed = value
                            service.update(current)
                        }
                    }))
            } footer: {
                Text(preferences.tr("Máy ảo chưa cài sẽ boot từ ISO; đã cài thì boot từ ổ đĩa. Máy ảo terminal cần khoá SSH của Cityiscoding cho root (trình thiết lập tự thêm).",
                                    "A VM that is not installed boots the ISO; an installed one boots its disk. The terminal VM needs Cityiscoding's SSH key for root (the setup adds it)."))
            }
            if service.runningID == vm.id {
                Section(preferences.tr("Console", "Console")) {
                    VMConsoleView().frame(height: 280).listRowInsets(EdgeInsets())
                }
            }
            Section {
                Text(VMGuestSSH.shared.publicKeyLine)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text(preferences.tr("Khoá SSH của Cityiscoding (cho /root/.ssh/authorized_keys)", "Cityiscoding's SSH key (for /root/.ssh/authorized_keys)"))
            }
            Section(preferences.tr("Lưu trữ", "Storage")) {
                let usage = service.diskUsage(vm)
                Text(verbatim: "disk.img: \(ByteCountFormatter.string(fromByteCount: usage.allocated, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: usage.virtual, countStyle: .file))")
                    .font(.system(size: 12.5, design: .monospaced))
                Text(service.bundleURL(for: vm).path)
                    .font(.system(size: 10.5, design: .monospaced)).foregroundColor(.secondary)
                if vm.hasInstaller {
                    Button(role: .destructive) {
                        service.removeInstaller(vm)
                    } label: {
                        Label(preferences.tr("Gỡ ISO (sau khi đã cài xong)", "Remove the ISO (after installing)"), systemImage: "opticaldisc")
                    }
                }
            }
            Section {
                Text(service.commandLine(vm, jit: jit.isEnabled))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                Button(copied ? preferences.tr("Đã chép", "Copied") : preferences.tr("Chép lệnh", "Copy command")) {
                    UIPasteboard.general.string = service.commandLine(vm, jit: jit.isEnabled)
                    copied = true
                }
            } header: {
                Text(preferences.tr("Lệnh QEMU", "QEMU command"))
            } footer: {
                Text(preferences.tr("Không có màn hình đồ hoạ: console serial và QMP đi qua unix socket để hiện trong terminal của Cityiscoding.",
                                    "Headless: the serial console and QMP use unix sockets so they can show up in a Cityiscoding terminal."))
            }
        }
        .navigationTitle(vm.name)
    }
}
