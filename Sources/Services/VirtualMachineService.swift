import Foundation
import UIKit

/// QEMU virtual machines, UTM-style (step 1 of docs/qemu-plan.md).
///
/// A VM is a folder `Documents/VMs/<name>.3012vm/` (visible in the Files app, like UTM's `.utm` bundles):
///  - `config.json` — architecture, RAM, CPU count, disk size;
///  - `disk.img`    — the VM's hard disk, a sparse raw image (takes real space only as the guest writes to it);
///  - `installer.iso` — the boot ISO imported from Files (removable once the system is installed).
///
/// Step 1 creates and manages these disks and builds the exact QEMU command line. The QEMU engine itself (UTM's
/// QEMU frameworks, see `.github/workflows/qemu-engine.yml`) is not embedded in this build yet, so a VM cannot
/// start; `engineStatus` reports that honestly instead of pretending.
public struct VirtualMachineConfig: Codable, Identifiable, Equatable {
    public enum Architecture: String, Codable, CaseIterable, Identifiable {
        case x86_64
        case aarch64
        public var id: String { rawValue }
        public var title: String { self == .x86_64 ? "x86_64 (PC)" : "ARM64 (aarch64)" }
    }

    public var id: UUID
    public var name: String
    public var architecture: Architecture
    public var memoryMB: Int
    public var cpuCount: Int
    public var diskSizeGB: Int
    public var hasInstaller: Bool
    public var installerName: String?
    public var createdAt: Date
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

    @Published public private(set) var machines: [VirtualMachineConfig] = []
    @Published public private(set) var busyMessage: String = ""
    @Published public var lastError: String = ""

    private init() {
        reload()
    }

    public var rootDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("VMs", isDirectory: true)
    }

    public func bundleURL(for vm: VirtualMachineConfig) -> URL {
        rootDirectory.appendingPathComponent(Self.safeName(vm.name) + ".3012vm", isDirectory: true)
    }

    public func diskURL(for vm: VirtualMachineConfig) -> URL { bundleURL(for: vm).appendingPathComponent("disk.img") }
    public func installerURL(for vm: VirtualMachineConfig) -> URL { bundleURL(for: vm).appendingPathComponent("installer.iso") }

    static func safeName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ."))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "VM" : String(cleaned.prefix(60))
    }

    // MARK: - Engine

    /// UTM ships each system emulator as `qemu-<arch>-softmmu.framework`; 3012 will embed the same in step 2.
    public var engineStatus: EngineStatus {
        guard let frameworks = Bundle.main.privateFrameworksURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: frameworks.path) else { return .missing }
        let targets = names.compactMap { name -> String? in
            guard name.hasPrefix("qemu-"), name.hasSuffix("-softmmu.framework") else { return nil }
            return String(name.dropFirst("qemu-".count).dropLast("-softmmu.framework".count))
        }
        return targets.isEmpty ? .missing : .bundled(targets: targets.sorted())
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

    private func save(_ vm: VirtualMachineConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(vm).write(to: bundleURL(for: vm).appendingPathComponent("config.json"), options: .atomic)
    }

    /// Creates the VM folder, a sparse disk of `diskSizeGB` and copies the ISO in (it can be several GB).
    public func create(name: String, architecture: VirtualMachineConfig.Architecture, memoryMB: Int, cpuCount: Int,
                       diskSizeGB: Int, iso: URL?) async -> Bool {
        lastError = ""
        var vm = VirtualMachineConfig(id: UUID(), name: Self.safeName(name), architecture: architecture,
                                      memoryMB: memoryMB, cpuCount: cpuCount, diskSizeGB: diskSizeGB,
                                      hasInstaller: false, installerName: nil, createdAt: Date())
        let bundle = bundleURL(for: vm)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: bundle.path) else {
            lastError = "Đã có máy ảo tên “\(vm.name)”."
            return false
        }
        do {
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            busyMessage = "Đang tạo ổ đĩa \(diskSizeGB) GB…"
            let disk = diskURL(for: vm)
            let bytes = UInt64(max(1, diskSizeGB)) * 1_073_741_824
            try await Task.detached(priority: .userInitiated) {
                // A sparse file: APFS only allocates the blocks the guest actually writes.
                guard FileManager.default.createFile(atPath: disk.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let handle = try FileHandle(forWritingTo: disk)
                defer { try? handle.close() }
                try handle.truncate(atOffset: bytes)
            }.value
            if let iso {
                busyMessage = "Đang chép ISO vào máy ảo…"
                let target = installerURL(for: vm)
                try await Task.detached(priority: .userInitiated) {
                    let scoped = iso.startAccessingSecurityScopedResource()
                    defer { if scoped { iso.stopAccessingSecurityScopedResource() } }
                    try FileManager.default.copyItem(at: iso, to: target)
                }.value
                vm.hasInstaller = true
                vm.installerName = iso.lastPathComponent
            }
            try save(vm)
            busyMessage = ""
            reload()
            return true
        } catch {
            busyMessage = ""
            lastError = "Không tạo được máy ảo: \(error.localizedDescription)"
            try? fm.removeItem(at: bundle)
            return false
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
        try? FileManager.default.removeItem(at: bundleURL(for: vm))
        reload()
    }

    /// Space the disk image really uses on the iPhone (sparse) vs. its virtual size.
    public func diskUsage(_ vm: VirtualMachineConfig) -> (allocated: Int64, virtual: Int64) {
        let url = diskURL(for: vm)
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
        return (Int64(values?.totalFileAllocatedSize ?? 0), Int64(values?.fileSize ?? 0))
    }

    // MARK: - QEMU command line

    /// Unix sockets have a ~104 byte path limit, so they live in the (shorter) temporary directory.
    public func socketPath(_ vm: VirtualMachineConfig, kind: String) -> String {
        let tmp = FileManager.default.temporaryDirectory.path
        return (tmp as NSString).appendingPathComponent("vm-\(vm.id.uuidString.prefix(8).lowercased())-\(kind).sock")
    }

    /// The arguments 3012 will pass to QEMU (headless: serial console → terminal tab, QMP for control).
    public func qemuArguments(_ vm: VirtualMachineConfig, jit: Bool) -> [String] {
        let disk = diskURL(for: vm).path
        var args: [String] = []
        switch vm.architecture {
        case .x86_64:
            args += ["-machine", "q35", "-cpu", "max"]
        case .aarch64:
            args += ["-machine", "virt", "-cpu", "max", "-bios", "edk2-aarch64-code.fd"]
        }
        args += ["-accel", jit ? "tcg,thread=multi,tb-size=256" : "tcg,thread=single",
                 "-smp", "\(max(1, vm.cpuCount))", "-m", "\(max(128, vm.memoryMB))",
                 "-drive", "if=none,id=hd0,file=\(disk),format=raw,cache=writethrough,discard=unmap",
                 "-device", "virtio-blk-pci,drive=hd0,bootindex=1"]
        if vm.hasInstaller {
            args += ["-drive", "if=none,id=cd0,file=\(installerURL(for: vm).path),format=raw,media=cdrom,readonly=on"]
            if vm.architecture == .x86_64 {
                args += ["-device", "ide-cd,drive=cd0,bootindex=0"]
            } else {
                args += ["-device", "virtio-scsi-pci,id=scsi0", "-device", "scsi-cd,drive=cd0,bootindex=0"]
            }
        }
        args += ["-netdev", "user,id=net0", "-device", "virtio-net-pci,netdev=net0",
                 "-display", "none", "-monitor", "none",
                 "-serial", "unix:\(socketPath(vm, kind: "serial")),server=on,wait=off",
                 "-qmp", "unix:\(socketPath(vm, kind: "qmp")),server=on,wait=off"]
        return args
    }

    public func commandLine(_ vm: VirtualMachineConfig, jit: Bool) -> String {
        let binary = "qemu-system-" + vm.architecture.rawValue
        return ([binary] + qemuArguments(vm, jit: jit).map { arg in
            arg.contains(" ") ? "'\(arg)'" : arg
        }).joined(separator: " ")
    }
}
