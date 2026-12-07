import SwiftUI

/// All virtual machines: add (terminal Linux or graphical OS), rename and resize, switch the terminal VM, open a
/// desktop VM's screen, reinstall another distribution, delete. One VM runs at a time.
struct VirtualMachinesSheet: View {
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showAdd = false
    @State private var pendingDelete: VirtualMachineConfig?

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    engineBanner
                } footer: {
                    Text(preferences.tr(
                        "Máy đánh dấu “terminal” chạy các tab terminal, extension và lệnh của agent. Mọi máy terminal dùng chung Cityiscoding/root = /root (chứa các dự án), nên đổi bản Linux vẫn giữ file.",
                        "The VM marked “terminal” runs the terminal tabs, extensions and agent commands. All terminal VMs share Cityiscoding/root = /root (your projects), so switching Linux keeps your files."
                    ))
                }

                Section(preferences.tr("Máy ảo (\(service.machines.count))", "Virtual machines (\(service.machines.count))")) {
                    if service.machines.isEmpty {
                        Text(preferences.tr("Chưa có máy ảo.", "No VM yet."))
                            .font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    ForEach(service.machines) { vm in
                        NavigationLink {
                            VirtualMachineDetail(machineID: vm.id, preferences: preferences)
                        } label: {
                            machineRow(vm)
                        }
                    }
                    .onDelete { offsets in
                        if let first = offsets.first { pendingDelete = service.machines[first] }
                    }
                    Button {
                        showAdd = true
                    } label: {
                        Label(preferences.tr("Thêm máy ảo…", "Add a VM…"), systemImage: "plus.circle.fill")
                    }
                    if !service.busyMessage.isEmpty {
                        HStack { ProgressView(); Text(service.busyMessage).font(.system(size: 12)) }
                    }
                    if !service.lastError.isEmpty {
                        Text(service.lastError).font(.system(size: 12)).foregroundColor(.orange)
                    }
                }
            }
            .navigationTitle(preferences.tr("Máy ảo", "Virtual machines"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showAdd) {
                VMSetupView(preferences: preferences, purpose: .addMachine, embedded: true, onSkip: { showAdd = false })
            }
            .alert(item: $pendingDelete) { vm in
                Alert(title: Text(preferences.tr("Xoá \(vm.name)?", "Delete \(vm.name)?")),
                      message: Text(preferences.tr("Ổ đĩa và ISO của máy ảo bị xoá vĩnh viễn. Cityiscoding/root và dự án được giữ.",
                                                   "The VM's disk and ISO are deleted permanently. Cityiscoding/root and projects are kept.")),
                      primaryButton: .destructive(Text(preferences.tr("Xoá", "Delete"))) { service.delete(vm) },
                      secondaryButton: .cancel())
            }
            .onAppear { service.reload() }
            .onReceive(NotificationCenter.default.publisher(for: .vmTerminalReady)) { _ in showAdd = false; dismiss() }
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
        Label(jit.isEnabled ? preferences.tr("JIT đang bật", "JIT is on") : preferences.tr("JIT đang tắt — máy ảo sẽ rất chậm", "JIT is off — VMs will be very slow"),
              systemImage: jit.isEnabled ? "bolt.fill" : "bolt.slash")
            .font(.system(size: 12))
            .foregroundColor(jit.isEnabled ? .green : .secondary)
    }

    private func summary(_ vm: VirtualMachineConfig) -> String {
        let system: String = vm.mode == .desktop ? vm.desktopOS.title : vm.linuxDistro.name
        let ram: String = vm.mode == .terminal && vm.autoMemory
            ? preferences.tr(" · RAM tự động (≥ \(vm.memoryMB) MB)", " · auto RAM (≥ \(vm.memoryMB) MB)") : " · \(vm.memoryMB) MB"
        let state: String = vm.installed ? "" : preferences.tr(" · chưa cài", " · not installed")
        return system + ram + " · \(vm.cpuCount) CPU" + state
    }

    private func machineRow(_ vm: VirtualMachineConfig) -> some View {
        let usage = service.diskUsage(vm)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: vm.mode == .desktop ? "display" : "terminal").font(.system(size: 12))
                Text(vm.name).font(.system(size: 14, weight: .semibold))
                if service.primaryID == vm.id {
                    Text("terminal").font(.system(size: 10, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.2)).cornerRadius(4)
                }
                if service.runningID == vm.id {
                    Image(systemName: "play.circle.fill").foregroundColor(.green).font(.system(size: 12))
                }
            }
            Text(verbatim: summary(vm))
                .font(.system(size: 11.5)).foregroundColor(.secondary)
            Text(verbatim: "Disk \(ByteCountFormatter.string(fromByteCount: usage.allocated, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: usage.virtual, countStyle: .file))")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
    }
}

private struct VirtualMachineDetail: View {
    let machineID: UUID
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var service = VirtualMachineService.shared
    @ObservedObject private var jit = JITStatusService.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var memoryMB = 1024
    @State private var autoMemory = true
    @State private var cpuCount = 2
    @State private var showReinstall = false
    @State private var showDisplay = false
    @State private var confirmDelete = false
    @State private var working = ""
    @State private var copied = false
    @State private var pendingSwitch: VMOpenRequest?
    @State private var confirmSwitch = false

    private var machine: VirtualMachineConfig? { service.machines.first { $0.id == machineID } }

    var body: some View {
        List {
            if let vm = machine {
                runSection(vm)
                editSection(vm)
                maintenanceSection(vm)
                if service.runningID == vm.id, vm.mode == .terminal {
                    Section(preferences.tr("Console", "Console")) {
                        VMConsoleView().frame(height: 260).listRowInsets(EdgeInsets())
                    }
                }
                infoSection(vm)
            }
        }
        .navigationTitle(machine?.name ?? "")
        .onAppear { load() }
        .onReceive(NotificationCenter.default.publisher(for: .vmTerminalReady)) { _ in showReinstall = false }
        .confirmationDialog(preferences.tr("Chuyển máy ảo?", "Switch VM?"), isPresented: $confirmSwitch, titleVisibility: .visible) {
            Button(preferences.tr("Tiếp tục", "Continue"), role: .destructive) {
                guard let request = pendingSwitch else { return }
                Task { await deferSwitch(request) }
            }
            Button(preferences.tr("Huỷ", "Cancel"), role: .cancel) {}
        } message: {
            Text(preferences.tr((VMGuestSetup.shared.phase.isWorking ? "Việc cài đặt đang chạy sẽ bị huỷ. " : "") + "Máy hiện tại sẽ được lưu và tắt, rồi Cityiscoding tự mở lại và khởi động máy đã chọn (cần StikDebug / StosDebug).", (VMGuestSetup.shared.phase.isWorking ? "The running install is abandoned. " : "") + "The current VM is flushed and stopped, then Cityiscoding reopens itself and starts the selected VM (needs StikDebug / StosDebug)."))
        }
        .sheet(isPresented: $showReinstall) {
            if let vm = machine {
                VMSetupView(preferences: preferences, purpose: .reinstall(vm), embedded: true, onSkip: { showReinstall = false })
            }
        }
        .fullScreenCover(isPresented: $showDisplay) {
            if let vm = machine {
                VMDisplayScreen(machine: vm, preferences: preferences) { showDisplay = false }
            }
        }
        .alert(isPresented: $confirmDelete) {
            Alert(title: Text(preferences.tr("Xoá máy ảo này?", "Delete this VM?")),
                  message: Text(preferences.tr("Ổ đĩa bị xoá vĩnh viễn. Cityiscoding/root và dự án được giữ.", "The disk is deleted permanently. Cityiscoding/root and projects are kept.")),
                  primaryButton: .destructive(Text(preferences.tr("Xoá", "Delete"))) {
                      if let vm = machine {
                          service.delete(vm)
                          dismiss()
                      }
                  },
                  secondaryButton: .cancel())
        }
    }

    private func load() {
        guard let vm = machine else { return }
        name = vm.name
        memoryMB = vm.memoryMB
        autoMemory = vm.autoMemory
        cpuCount = vm.cpuCount
    }

    @ViewBuilder
    private func runSection(_ vm: VirtualMachineConfig) -> some View {
        Section {
            if service.runningID == vm.id {
                Button(role: .destructive) {
                    Task { await service.stop() }
                } label: {
                    Label(preferences.tr("Tắt máy ảo", "Shut down"), systemImage: "stop.fill")
                }
            }
            if vm.mode == .desktop {
                Button {
                    Task { await openDesktop(vm) }
                } label: {
                    Label(preferences.tr("Mở màn hình", "Open the screen"), systemImage: "display")
                }
                .disabled(service.startInFlight)
            } else {
                if service.primaryID != vm.id || service.runningID != vm.id {
                    Button {
                        Task { await useAsTerminal(vm) }
                    } label: {
                        Label(service.primaryID == vm.id ? preferences.tr("Khởi động terminal", "Start the terminal")
                              : preferences.tr("Dùng làm terminal", "Use as the terminal"), systemImage: "terminal")
                    }
                    .disabled(!vm.installed || service.startInFlight)
                }
                if !vm.installed {
                    Text(preferences.tr("Chưa cài xong: bấm “Cài lại” để chạy trình thiết lập.", "Not installed yet: tap “Reinstall” to run the setup."))
                        .font(.system(size: 12)).foregroundColor(.secondary)
                }
            }
            if !working.isEmpty {
                Text(working).font(.system(size: 12)).foregroundColor(.secondary)
            }
            if !service.lastError.isEmpty {
                Text(service.lastError).font(.system(size: 12)).foregroundColor(.orange)
            }
            if case .failed(let reason) = service.runState {
                Text(reason).font(.system(size: 11, design: .monospaced)).foregroundColor(.red)
            }
        }
    }

    private func editSection(_ vm: VirtualMachineConfig) -> some View {
        let locked = service.runningID == vm.id
        return Section {
            TextField(preferences.tr("Tên", "Name"), text: $name)
                .disabled(locked)
            if vm.mode == .terminal {
                Toggle(preferences.tr("RAM tự động theo bộ nhớ còn trống", "Auto RAM from free memory"), isOn: $autoMemory)
                    .disabled(locked)
                if autoMemory {
                    let limit = VirtualMachineService.autoMemoryGrowthLimitMB
                    Text(preferences.tr(
                        "Tự giảm khi iPhone thiếu bộ nhớ; tự tăng tối đa \(limit) MB để app ít bị iOS đóng khi chạy nền (máy ảo càng lớn, app càng dễ bị đóng).",
                        "Shrinks when the iPhone runs short; grows to \(limit) MB at most so iOS is less likely to end the app in the background (the bigger the VM, the sooner it does)."))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Stepper(value: $memoryMB, in: 256...VirtualMachineService.maximumMemoryMB, step: 256) {
                Text(verbatim: (vm.mode == .terminal && autoMemory ? preferences.tr("RAM tối thiểu: ", "Minimum RAM: ") : "RAM: ") + "\(memoryMB) MB")
            }
            .disabled(locked)
            Stepper(value: $cpuCount, in: 1...max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))) {
                Text(verbatim: "CPU: \(cpuCount)")
            }
            .disabled(locked)
            Button(preferences.tr("Lưu thay đổi", "Save changes")) {
                var updated = vm
                updated.autoMemory = vm.mode == .terminal && autoMemory
                updated.memoryMB = memoryMB
                updated.cpuCount = cpuCount
                service.update(updated)
                if service.rename(updated, to: name) { working = preferences.tr("Đã lưu.", "Saved.") }
                service.reload()
            }
            .disabled(locked || name.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text(preferences.tr("Chỉnh sửa", "Edit"))
        } footer: {
            if locked {
                Text(preferences.tr("Tắt máy ảo để chỉnh sửa.", "Shut the VM down to edit it."))
            }
        }
    }

    private func maintenanceSection(_ vm: VirtualMachineConfig) -> some View {
        Section {
            Button {
                showReinstall = true
            } label: {
                Label(preferences.tr("Cài lại / đổi bản Linux…", "Reinstall / switch Linux…"), systemImage: "arrow.clockwise.circle")
            }
            .disabled(service.runState.isActive && service.runningID == vm.id)
            if vm.mode == .terminal, service.runningID == vm.id, service.primaryID == vm.id {
                Button {
                    Task { await exportSystemFolders() }
                } label: {
                    Label(preferences.tr("Xuất bản sao /etc, /opt, /var ra Tệp", "Copy /etc, /opt, /var into Files"), systemImage: "square.and.arrow.up.on.square")
                }
            }
            if vm.hasInstaller, vm.installed {
                Button {
                    service.removeInstaller(vm)
                } label: {
                    Label(preferences.tr("Gỡ ISO cài đặt", "Remove the installer ISO"), systemImage: "opticaldisc")
                }
                .disabled(service.runningID == vm.id)
            }
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label(preferences.tr("Xoá máy ảo", "Delete VM"), systemImage: "trash")
            }
            .disabled(service.runningID == vm.id)
        }
    }

    private func infoSection(_ vm: VirtualMachineConfig) -> some View {
        Section {
            let usage = service.diskUsage(vm)
            Text(verbatim: "disk.img (\(vm.diskFormat)): \(ByteCountFormatter.string(fromByteCount: usage.allocated, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: usage.virtual, countStyle: .file))")
                .font(.system(size: 12, design: .monospaced))
            if vm.mode == .terminal {
                Text(VMGuestSSH.shared.publicKeyLine)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
            }
            Button(copied ? preferences.tr("Đã chép lệnh QEMU", "QEMU command copied") : preferences.tr("Chép lệnh QEMU", "Copy the QEMU command")) {
                UIPasteboard.general.string = service.commandLine(vm, jit: jit.isEnabled)
                copied = true
            }
        } header: {
            Text(preferences.tr("Thông tin", "Details"))
        }
    }

    private func deferSwitch(_ request: VMOpenRequest) async {
        guard request.save() else {
            service.lastError = preferences.tr("Không lưu được yêu cầu chuyển máy.", "Could not save the VM switch request.")
            return
        }
        AlpineTerminalManager.shared.closeForMachineSwitch()
        working = preferences.tr("Đang tắt máy hiện tại…", "Stopping the current VM…")
        let stopped = await service.stopForSwitch()
        working = ""
        if stopped, service.relaunchForPendingRequest() { return }
        service.lastError = stopped
            ? preferences.tr("Đã tắt máy. Vuốt đóng hẳn ứng dụng rồi mở lại: máy đã chọn tự khởi động.", "VM stopped. Swipe the app closed and reopen it: the selected VM starts by itself.")
            : preferences.tr("Máy chưa tắt gọn. Đóng hẳn ứng dụng và mở lại để tiếp tục.", "VM did not stop cleanly. Close the app completely and reopen it to continue.")
    }

    private func stopOtherMachine(_ vm: VirtualMachineConfig) async -> Bool {
        let installing = VMGuestSetup.shared.phase.isWorking
        guard service.runState.isActive || installing, service.runningID != vm.id else { return true }
        pendingSwitch = VMOpenRequest(target: vm.id, action: vm.mode == .desktop ? .desktop : (vm.installed ? .terminal : .install))
        confirmSwitch = true
        return false
    }

    private func useAsTerminal(_ vm: VirtualMachineConfig) async {
        service.lastError = ""
        guard await stopOtherMachine(vm) else { return }
        if service.primaryID != vm.id {
            AlpineTerminalManager.shared.closeForMachineSwitch()
            service.primaryID = vm.id
        }
        working = preferences.tr("Đang khởi động \(vm.name)…", "Starting \(vm.name)…")
        let ok = await AlpineRuntimeService.shared.prepare()
        working = ok ? preferences.tr("\(vm.name) đã sẵn sàng.", "\(vm.name) is ready.") : ""
        if ok { VMOpenRequest.clear(); NotificationCenter.default.post(name: .vmTerminalReady, object: nil) }
        if !ok, case .failed(let reason) = AlpineRuntimeService.shared.state { service.lastError = reason }
    }

    private func openDesktop(_ vm: VirtualMachineConfig) async {
        service.lastError = ""
        guard await stopOtherMachine(vm) else { return }
        if service.runningID != vm.id, VMGuestSetup.canAutoInstallDesktop(vm) {
            guard await VMGuestSetup.shared.installDesktop(vm) else {
                service.lastError = VMGuestSetup.shared.step
                return
            }
        } else if service.runningID != vm.id {
            do {
                try await service.start(vm, bootInstaller: !vm.installed)
            } catch {
                service.lastError = error.localizedDescription
                return
            }
        }
        VMOpenRequest.clear()
        showDisplay = true
    }

    private func exportSystemFolders() async {
        working = preferences.tr("Đang chép /etc, /opt, /var…", "Copying /etc, /opt, /var…")
        let script = """
        d="/root/he-thong-linux/$(date +%Y%m%d-%H%M%S)"
        mkdir -p "$d/var" || exit 1
        cp -R /etc "$d/etc" 2>/dev/null
        mkdir -p "$d/opt"; for e in /opt/*; do [ -e "$e" ] && [ "$e" != /opt/3012-ext ] && cp -R "$e" "$d/opt/" 2>/dev/null; done
        for e in lib log; do [ -d "/var/$e" ] && cp -R "/var/$e" "$d/var/$e" 2>/dev/null; done
        # Password hashes and SSH host keys stay inside the VM.
        rm -rf "$d"/etc/shadow* "$d"/etc/gshadow* "$d"/etc/ssh/ssh_host_*_key
        echo "$d"
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 900)
        let folder = result.output.split(separator: "\n").last.map(String.init) ?? ""
        working = folder.hasPrefix("/root/")
            ? preferences.tr("Đã chép vào Tệp › Cityiscoding › root/", "Copied to Files › Cityiscoding › root/") + String(folder.dropFirst("/root/".count))
            : preferences.tr("Không chép được.", "Copy failed.")
    }
}
