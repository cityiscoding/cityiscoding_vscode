import Foundation

/// QEMU devices of a graphical VM: a display served over VNC on a unix socket, USB keyboard and
/// absolute-pointer tablet, and disk / installer buses the guest has drivers for out of the box.
public enum DesktopVMProfile {
    public enum GuestOS: String, Codable, CaseIterable, Identifiable {
        case linux, windows
        public var id: String { rawValue }
        public var title: String { self == .linux ? "Linux (GUI)" : "Windows (ARM64)" }
    }

    /// QEMU device id of the installer disc, so it can be unplugged while running.
    public static let installerDeviceID = "installcd"

    /// Windows 11 needs ARMv8.1 atomics; cortex-a76 has them without the slow-to-emulate extras of `max`.
    public static func cpuModel(_ os: GuestOS) -> String { os == .windows ? "cortex-a76" : "cortex-a72" }

    private static func escape(_ value: String) -> String { value.replacingOccurrences(of: ",", with: ",,") }

    public static func arguments(os: GuestOS, disk: String, diskFormat: String, installerISO: String?,
                                 vncSocket: String) -> [String] {
        var args: [String] = []
        let drive = "if=none,id=hd0,file=\(escape(disk)),format=\(diskFormat),cache=writeback,discard=unmap,detect-zeroes=unmap"
        args += ["-drive", drive]
        switch os {
        case .windows:
            // Windows has NVMe, xHCI and (via ramfb) basic display drivers built in; the network card is USB.
            args += ["-device", "nvme,drive=hd0,serial=3012disk,bootindex=1",
                     "-device", "ramfb",
                     "-netdev", "user,id=net0",
                     "-device", "qemu-xhci,id=xhci,p2=8,p3=8",
                     "-device", "usb-net,netdev=net0,bus=xhci.0"]
        case .linux:
            args += ["-device", "virtio-blk-pci,drive=hd0,bootindex=1",
                     // 16:9 fills a phone in landscape better than the default 1280×800.
                     "-device", "virtio-gpu-pci,xres=1280,yres=720",
                     "-netdev", "user,id=net0",
                     "-device", "virtio-net-pci,netdev=net0,romfile=",
                     "-device", "qemu-xhci,id=xhci,p2=8,p3=8"]
        }
        args += ["-device", "usb-kbd,bus=xhci.0", "-device", "usb-tablet,bus=xhci.0"]
        if let installerISO {
            args += ["-drive", "if=none,id=cd0,file=\(escape(installerISO)),format=raw,media=cdrom,readonly=on",
                     "-device", "usb-storage,id=\(installerDeviceID),bus=xhci.0,drive=cd0,removable=on,bootindex=0"]
        }
        args += ["-vnc", "unix:\(escape(vncSocket))"]
        return args
    }
}
