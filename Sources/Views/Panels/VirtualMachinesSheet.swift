import SwiftUI
import UniformTypeIdentifiers

/// QEMU virtual machines (experimental, step 1): create a VM disk on the iPhone, import a boot ISO, see the QEMU
/// command line. Starting a VM needs the QEMU engine, which a later build embeds (docs/qemu-plan.md).
struct VirtualMachinesSheet: View {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showCreate = false
    @State private var pendingDelete: VirtualMachineConfig?

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    engineBanner
                } footer: {
                    Text(preferences.tr(
                        "Alpine trong terminal chạy bằng iSH (giả lập lệnh Linux, không có kernel) nên không boot được ISO. Máy ảo ở đây dùng QEMU giống UTM: boot ISO thật với ổ đĩa riêng lưu trên iPhone (Tệp → 3012 → VMs). Cần JIT để chạy nhanh; không có JIT QEMU phải thông dịch (chậm hơn nhiều).",
                        "The terminal's Alpine runs on iSH (it emulates Linux system calls, there is no kernel), so it cannot boot an ISO. These VMs use QEMU like UTM: a real ISO boot with its own disk stored on the iPhone (Files → 3012 → VMs). JIT makes it fast; without JIT QEMU has to interpret (much slower)."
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
            Label(preferences.tr("Engine QEMU chưa có trong bản build này (bước 2). Hiện có thể tạo ổ đĩa, nạp ISO và xem lệnh QEMU.",
                                 "The QEMU engine is not in this build yet (step 2). You can already create disks, import ISOs and see the QEMU command."),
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
            Text(vm.name).font(.system(size: 14, weight: .semibold))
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
                        "Với Alpine nên dùng bản “virt” (alpine-virt-…-x86_64.iso hoặc -aarch64.iso): nó xuất console ra cổng serial mà 3012 hiển thị như một terminal.",
                        "For Alpine use the “virt” image (alpine-virt-…-x86_64.iso or -aarch64.iso): it puts the console on the serial port, which 3012 shows as a terminal."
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
                                let ok = await service.create(name: name, architecture: architecture, memoryMB: memoryMB,
                                                              cpuCount: cpuCount, diskSizeGB: diskSizeGB, iso: iso)
                                creating = false
                                if ok { dismiss() }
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
                Button {
                } label: {
                    Label(preferences.tr("Khởi động", "Start"), systemImage: "play.fill")
                }
                .disabled(true)
                Text(service.engineStatus.isAvailable
                     ? preferences.tr("Khởi động VM sẽ có ở bước 2 (kết nối console serial vào tab terminal).", "Starting a VM arrives in step 2 (serial console in a terminal tab).")
                     : preferences.tr("Chưa thể khởi động: bản build này chưa kèm engine QEMU (bước 2 của kế hoạch).", "Cannot start yet: this build does not include the QEMU engine (step 2 of the plan)."))
                    .font(.system(size: 12)).foregroundColor(.secondary)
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
                Text(preferences.tr("Không có màn hình đồ hoạ: console serial và QMP đi qua unix socket để hiện trong terminal của 3012.",
                                    "Headless: the serial console and QMP use unix sockets so they can show up in a 3012 terminal."))
            }
        }
        .navigationTitle(vm.name)
    }
}
