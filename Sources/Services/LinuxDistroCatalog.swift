import Foundation

/// A Linux the terminal VM can be set up with.
public struct LinuxDistro: Identifiable, Equatable {
    public enum Family: String, Codable { case alpine, debian, ubuntu, openwrt, void }
    public enum Kind: Equatable {
        /// Boots the installer ISO; Cityiscoding drives `setup-alpine` over the serial console.
        case alpineInstaller
        /// A ready-made disk image configured on first boot by cloud-init (no installer to click through).
        case cloudImage
        /// A ready disk image without cloud-init, configured over its own SSH server (DietPi).
        case sshImage
        /// The Debian netboot ISO, installed unattended onto the disk with a preseed file.
        case netInstaller
        /// Boots the Alpine ISO as a live system whose script (`GuestScripts.helperInstall`) writes another distribution
        /// onto the disk from its official image or root filesystem (OpenWrt, Void), then boots the disk.
        case helperInstaller
    }

    public let id: String
    public let name: String
    public let family: Family
    public let kind: Kind
    /// Directory that holds the image and its checksum list (cloud images only).
    public let baseURL: String
    public let fileName: String
    public let checksumFileName: String
    public let downloadMB: Int
    public let minDiskGB: Int
    public let minMemoryMB: Int
    public let viSummary: String
    public let enSummary: String
    /// For servers that put the release number in the file name: a regular expression the newest image is picked
    /// with from the `baseURL` index. `fileName` is then empty and the checksum is `<file>.sha512`.
    public var filePattern: String? = nil

    /// The download is the system disk itself (no installer).
    public var usesDiskImage: Bool { kind == .cloudImage || kind == .sshImage }
    /// Set up from the Alpine installer ISO (Alpine itself, or another system written by the helper script).
    public var bootsAlpineISO: Bool { kind == .alpineInstaller || kind == .helperInstaller }
    public var packageManager: String {
        switch family {
        case .alpine, .openwrt: return "apk"
        case .void: return "xbps"
        case .debian, .ubuntu: return "apt"
        }
    }
    /// "Alpine", "Debian 13", "Ubuntu 24.04": machine names and terminal tab titles.
    public var shortName: String {
        var short = name.replacingOccurrences(of: " Linux", with: "").replacingOccurrences(of: " LTS", with: "")
        if let paren = short.range(of: " (") { short = String(short[..<paren.lowerBound]) }
        return short
    }
    public var imageURL: String { baseURL + fileName }
    public var checksumURL: String { baseURL + checksumFileName }

    public static let alpine = LinuxDistro(
        id: "alpine", name: "Alpine Linux", family: .alpine, kind: .alpineInstaller,
        baseURL: "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/aarch64/", fileName: "",
        checksumFileName: "latest-releases.yaml", downloadMB: 80, minDiskGB: 4, minMemoryMB: 512,
        viSummary: "Nhẹ và nhanh nhất. apk, sudo, lệnh apt tương thích. Thư viện cần glibc có thể không chạy.",
        enSummary: "Lightest and fastest. apk, sudo and an apt-compatible command. Some glibc-only binaries will not run.")

    /// The official Alpine cloud image: a ready disk, so there is no installer to wait for. Alpine renamed these files:
    /// `generic_alpine-<version>-aarch64-uefi-cloudinit-r<n>.qcow2` up to 3.24.1, `alpine-<version>-aarch64-cloudinit-r<n>.qcow2`
    /// from 3.24.2 (started by Limine instead of GRUB, still from UEFI). Only the old name matched here, which kept
    /// finding 3.24.1 until `latest-stable` moved to 3.25 (no old name left). Both names match now, so an image
    /// downloaded before the rename is still found in the cache.
    public static let alpineCloud = LinuxDistro(
        id: "alpine-cloud", name: "Alpine (ảnh đĩa sẵn)", family: .alpine, kind: .cloudImage,
        baseURL: "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/cloud/", fileName: "",
        checksumFileName: "", downloadMB: 207, minDiskGB: 4, minMemoryMB: 512,
        viSummary: "Alpine chính thức đã cài sẵn trên ổ đĩa: tải xong là chạy, không qua trình cài đặt.",
        enSummary: "Official Alpine already installed on a disk image: boots right after the download, no installer.",
        filePattern: "(?:generic_)?alpine-[0-9]+\\.[0-9]+\\.[0-9]+-aarch64-(?:uefi-)?cloudinit-r[0-9]+\\.qcow2")

    /// Alpine's "tiny" cloud image: configured by tiny-cloud (a few shell scripts) instead of cloud-init (Python), so
    /// the first boot is short and nothing heavy stays installed. Same Alpine and apk as the installer gives. Named like
    /// `alpineCloud`'s image, with `tiny` for `cloudinit`.
    public static let alpineTiny = LinuxDistro(
        id: "alpine-tiny", name: "Alpine Tiny (ảnh đĩa sẵn)", family: .alpine, kind: .cloudImage,
        baseURL: "https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/cloud/", fileName: "",
        checksumFileName: "", downloadMB: 139, minDiskGB: 4, minMemoryMB: 512,
        viSummary: "Alpine chính thức dựng sẵn, cấu hình bằng tiny-cloud (không cần Python/cloud-init): không qua trình cài đặt. apk, musl; thư viện cần glibc có thể không chạy.",
        enSummary: "Official ready-made Alpine configured by tiny-cloud (no Python / cloud-init): no installer. apk, musl; some glibc-only binaries will not run.",
        filePattern: "(?:generic_)?alpine-[0-9]+\\.[0-9]+\\.[0-9]+-aarch64-(?:uefi-)?tiny-r[0-9]+\\.qcow2")

    /// OpenWrt for ARM SystemReady (armsr/armv8): the newest stable release's official image, written onto the disk from
    /// the Alpine ISO and given OpenSSH, the 9p modules and the tools the app uses. OpenWrt packages no Node.js.
    public static let openwrt = LinuxDistro(
        id: "openwrt-armsr", name: "OpenWrt (armsr/armv8)", family: .openwrt, kind: .helperInstaller,
        baseURL: alpine.baseURL, fileName: "", checksumFileName: alpine.checksumFileName, downloadMB: 14, minDiskGB: 2, minMemoryMB: 256,
        viSummary: "Nhẹ nhất: ảnh chính thức ~14 MB (musl, BusyBox, apk), khởi động vài giây. Cài qua ISO Alpine, thêm OpenSSH, thư mục chia sẻ, bash, git, Python. Không có Node.js: extension và agent cần Node không chạy.",
        enSummary: "The lightest: official ~14 MB image (musl, BusyBox, apk), boots in seconds. Installed via the Alpine ISO with OpenSSH, shared folders, bash, git, Python. No Node.js: extensions and Node-based agents do not run.")

    /// Void Linux (glibc, runit, xbps) from its official aarch64 ROOTFS, put on the disk from the Alpine ISO.
    public static let voidLinux = LinuxDistro(
        id: "void-glibc", name: "Void Linux (glibc)", family: .void, kind: .helperInstaller,
        baseURL: alpine.baseURL, fileName: "", checksumFileName: alpine.checksumFileName, downloadMB: 46, minDiskGB: 4, minMemoryMB: 512,
        viSummary: "Void chính thức: runit (khởi động vài giây), xbps, glibc nên chạy được chương trình chỉ có bản glibc. Cài qua ISO Alpine từ ROOTFS ~46 MB, kernel và gói tải thêm khi cài.",
        enSummary: "Official Void: runit (boots in seconds), xbps, glibc, so glibc-only programs run. Installed via the Alpine ISO from the ~46 MB ROOTFS; the kernel and packages download during the install.")

    /// DietPi's official ARM64 virtual machine image (the x86_64 builds cannot run: the engine is aarch64).
    public static let dietpi = LinuxDistro(
        id: "dietpi-trixie", name: "DietPi (Debian 13)", family: .debian, kind: .sshImage,
        baseURL: "https://dietpi.com/downloads/images/", fileName: "DietPi_VM-UEFI-ARMv8-Trixie.qcow2",
        checksumFileName: "DietPi_VM-UEFI-ARMv8-Trixie.qcow2.sha256", downloadMB: 289, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "Debian tối giản đã dựng sẵn cho máy ảo: apt, sudo, glibc. Tải xong là cấu hình tự động, không qua trình cài.",
        enSummary: "A trimmed Debian built for virtual machines: apt, sudo, glibc. Configured automatically, no installer.")

    /// Debian's network installer, answered by a preseed file. Everything else is downloaded during the install.
    public static let debianNetboot = LinuxDistro(
        id: "debian-13-netboot", name: "Debian 13 Netboot (mini.iso)", family: .debian, kind: .netInstaller,
        baseURL: "https://deb.debian.org/debian/dists/trixie/main/installer-arm64/current/images/", fileName: "netboot/mini.iso",
        checksumFileName: "SHA256SUMS", downloadMB: 197, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "Cài Debian sạch từ bộ cài mạng, tự động hoàn toàn. Tải ban đầu nhỏ nhưng còn tải thêm khi cài; lâu nhất (có thể hơn 1 giờ).",
        enSummary: "A clean Debian from the network installer, fully unattended. Small first download, more during the install; the slowest (can exceed an hour).")

    public static let debian11 = LinuxDistro(
        id: "debian-11", name: "Debian 11 (bullseye)", family: .debian, kind: .cloudImage,
        baseURL: "https://cloud.debian.org/images/cloud/bullseye/latest/", fileName: "debian-11-generic-arm64.qcow2",
        checksumFileName: "SHA512SUMS", downloadMB: 317, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "Debian nhẹ nhất, cho script yêu cầu Debian 11. Đã hết hỗ trợ bảo mật (LTS) từ 8/2026 (app lấy gói từ archive.debian.org); Node của distro quá cũ nên app cài Node.js 22 chính thức.",
        enSummary: "Debian, for scripts that require Debian 11. Long-term support ended in August 2026 (packages come from archive.debian.org); its Node is too old, so the app installs the official Node.js 22.")

    public static let debian12 = LinuxDistro(
        id: "debian-12", name: "Debian 12 (bookworm)", family: .debian, kind: .cloudImage,
        baseURL: "https://cloud.debian.org/images/cloud/bookworm/latest/", fileName: "debian-12-generic-arm64.qcow2",
        checksumFileName: "SHA512SUMS", downloadMB: 415, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "apt, sudo, glibc: tương thích cao nhất với thư viện và script cài đặt viết cho Debian/Ubuntu.",
        enSummary: "apt, sudo, glibc: the best compatibility with libraries and Debian/Ubuntu install scripts.")

    public static let debian13 = LinuxDistro(
        id: "debian-13", name: "Debian 13 (trixie)", family: .debian, kind: .cloudImage,
        baseURL: "https://cloud.debian.org/images/cloud/trixie/latest/", fileName: "debian-13-generic-arm64.qcow2",
        checksumFileName: "SHA512SUMS", downloadMB: 412, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "Debian mới nhất: apt, sudo, Node 20, Python 3.13.",
        enSummary: "Newest Debian: apt, sudo, Node 20, Python 3.13.")

    public static let ubuntu2404 = LinuxDistro(
        id: "ubuntu-24.04", name: "Ubuntu 24.04 LTS", family: .ubuntu, kind: .cloudImage,
        baseURL: "https://cloud-images.ubuntu.com/noble/current/", fileName: "noble-server-cloudimg-arm64.img",
        checksumFileName: "SHA256SUMS", downloadMB: 590, minDiskGB: 10, minMemoryMB: 1024,
        viSummary: "Ubuntu Server: apt, sudo. Nặng hơn Debian, khởi động lâu hơn.",
        enSummary: "Ubuntu Server: apt, sudo. Heavier than Debian and slower to boot.")

    /// The official "minimal" cloud image: no desktop and no manuals, about a third of the server image.
    public static let ubuntuMinimal = LinuxDistro(
        id: "ubuntu-24.04-minimal", name: "Ubuntu 24.04 Minimal", family: .ubuntu, kind: .cloudImage,
        baseURL: "https://cloud-images.ubuntu.com/minimal/releases/noble/release/", fileName: "ubuntu-24.04-minimal-cloudimg-arm64.img",
        checksumFileName: "SHA256SUMS", downloadMB: 200, minDiskGB: 8, minMemoryMB: 768,
        viSummary: "Bản có apt nhẹ nhất: Ubuntu tối giản, chỉ terminal (sudo, apt, glibc, không giao diện). Đã kiểm chứng tự động: cài, thư mục chia sẻ, đăng nhập lại.",
        enSummary: "Minimal Ubuntu, terminal only (native sudo, apt, glibc, no desktop).")

    public static let ubuntu2204 = LinuxDistro(
        id: "ubuntu-22.04", name: "Ubuntu 22.04 LTS", family: .ubuntu, kind: .cloudImage,
        baseURL: "https://cloud-images.ubuntu.com/jammy/current/", fileName: "jammy-server-cloudimg-arm64.img",
        checksumFileName: "SHA256SUMS", downloadMB: 620, minDiskGB: 10, minMemoryMB: 1024,
        viSummary: "Ubuntu Server cũ hơn, cho script yêu cầu 22.04.",
        enSummary: "Older Ubuntu Server, for scripts that require 22.04.")

    /// What the setup screen offers: only light systems that the CI boot test (Tools/ci/guest_boot_test.py) installs,
    /// runs the app's hooks on and checks the shared folders of. The hour-long network installer (`debianNetboot`)
    /// and the end-of-life `debian11` stay in `all` so machines made by earlier builds keep working.
    public static let selectable: [LinuxDistro] = [dietpi, ubuntuMinimal, alpine, alpineTiny]
    /// Every system a VM on disk may be: machines made by earlier builds keep working.
    /// (Listed explicitly: 17f7f05 took netboot / Debian 11 out of `selectable`, which silently dropped them from here too,
    /// so an existing "Debian 13 Netboot" VM was looked up as Alpine.)
    public static let all: [LinuxDistro] = selectable + [debian13, openwrt, voidLinux, debianNetboot, debian11, alpineCloud, debian12,
                                                         ubuntu2404, ubuntu2204]

    public static func find(_ id: String?) -> LinuxDistro {
        all.first { $0.id == id } ?? alpine
    }

    /// The newest file of an index page matching `pattern` (version numbers compared numerically).
    public static func newestFile(matching pattern: String, inIndex html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "href=\"(" + pattern + ")\"") else { return nil }
        let text = html as NSString
        let names = regex.matches(in: html, range: NSRange(location: 0, length: text.length)).map { text.substring(with: $0.range(at: 1)) }
        return names.max(by: isOlder)
    }

    /// Orders file names by the version they carry: compared from the first digit on, numbers numerically, so a series
    /// that was renamed ("generic_alpine-3.24.1-…", then "alpine-3.24.2-…") still sorts by version, not by prefix.
    public static func isOlder(_ first: String, _ second: String) -> Bool {
        func version(_ name: String) -> String {
            name.firstIndex { ("0"..."9").contains($0) }.map { String(name[$0...]) } ?? name
        }
        return version(first).compare(version(second), options: .numeric) == .orderedAscending
    }

    /// The digest of `file` in a `sha256sum`/`sha512sum` list (`<hex>  name` or `<hex> *name`).
    public static func digest(of file: String, inList text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            var name = String(parts[parts.count - 1])
            if name.hasPrefix("*") { name.removeFirst() }
            // debian-installer's list names files by path ("./netboot/mini.iso").
            if name.hasPrefix("./") { name.removeFirst(2) }
            if name == file, parts[0].allSatisfy({ $0.isHexDigit }) { return parts[0].lowercased() }
        }
        return nil
    }
}

/// The cloud-init "NoCloud" seed a cloud image reads on its first boot (a small FAT disk labelled `cidata`).
public enum CloudSeed {
    /// Printed on the serial console when the first boot has finished configuring the system.
    public static let readyMarker = "3012-CLOUD-READY"
    public static let failedMarker = "3012-CLOUD-FAILED"

    public static func metaData(instanceID: String) -> String {
        """
        instance-id: \(instanceID)
        local-hostname: cityiscoding-vm

        """
    }

    public static func userData(publicKey: String, family: LinuxDistro.Family = .debian) -> String {
        let body = family == .alpine ? GuestScripts.cloudFirstBootAlpine : GuestScripts.cloudFirstBoot
        let script = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "      " + $0 }.joined(separator: "\n")
        let key = publicKey.replacingOccurrences(of: "\"", with: "")
        let early = GuestScripts.cloudEarlyBoot.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "    " + $0 }.joined(separator: "\n")
        // The early script only concerns systemd.
        let bootcommands = family == .alpine ? "" : "bootcmd:\n  - |\n" + early + "\n"
        // Alpine's tiny-cloud runs each runcmd entry with `sh -c "<entry>"`, so it needs the command as a string (an
        // argv list ran nothing there); cloud-init accepts both forms.
        return """
        #cloud-config
        \(bootcommands)disable_root: false
        ssh_pwauth: false
        manage_etc_hosts: true
        users:
          - name: root
            lock_passwd: true
            ssh_authorized_keys:
              - "\(key)"
        write_files:
          - path: /usr/local/sbin/cityiscoding-firstboot
            permissions: '0755'
            content: |
        \(script)
        runcmd:
          - \(family == .alpine ? "/usr/local/sbin/cityiscoding-firstboot" : "[ /usr/local/sbin/cityiscoding-firstboot ]")

        """
    }
}
