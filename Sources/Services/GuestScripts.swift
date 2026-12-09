import Foundation

/// Shell scripts that run inside the terminal VM. Kept apart from the Swift services (and free of iOS imports) so
/// they can be extracted and tested against real Alpine / Debian userlands.
public enum GuestScripts {
    /// Where the app leaves `desktopShares` for a desktop VM (inside the `documents` share, so the guest reaches it
    /// after mounting that one share by hand).
    public static let desktopSharesFolder = ".cityiscoding-vm"
    public static let desktopSharesFile = "desktop-shares.sh"

    /// Typed into a terminal of a graphical Linux VM (it has no SSH key of the app): mounts the `documents` share,
    /// then runs `desktopShares` from it, as root (sudo when the user is not root).
    public static let desktopSharesCommand =
        "S=; [ \"$(id -u)\" = 0 ] || S=sudo; $S sh -c 'modprobe 9pnet_virtio; modprobe 9p; mkdir -p /mnt/3012/documents; "
        + "mountpoint -q /mnt/3012/documents || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144 documents /mnt/3012/documents; "
        + "sh /mnt/3012/documents/\(desktopSharesFolder)/\(desktopSharesFile)'\n"

    /// Mounts in a desktop VM the same iPhone folders the terminal VMs use (projects = Cityiscoding/root, www, srv,
    /// the app's Documents, extensions) under /mnt/3012, at every boot (fstab, nofail), and links them into each
    /// home. Files on the shares belong to the iPhone, not to the desktop user, so write access to the project
    /// folders is opened once (not under .ssh). Alpine: acpid, so the power button (and switching VMs) shuts it
    /// down cleanly instead of waiting 45 s.
    public static let desktopShares = #"""
    #!/bin/sh
    # Cityiscoding: thư mục dùng chung cho máy ảo giao diện / shared folders for a desktop VM
    [ "$(id -u)" = 0 ] || { echo "Cần root (sudo) / needs root"; exit 1; }
    for m in 9pnet_virtio 9p; do modprobe "$m" 2>/dev/null; done
    mkdir -p /etc/modules-load.d && printf '9pnet_virtio\n9p\n' > /etc/modules-load.d/3012.conf
    if [ -f /etc/alpine-release ]; then
      for m in 9pnet_virtio 9p; do grep -qx "$m" /etc/modules 2>/dev/null || echo "$m" >> /etc/modules; done
      rc-update add localmount boot >/dev/null 2>&1
      rc-update add acpid default >/dev/null 2>&1; rc-service acpid start >/dev/null 2>&1
    fi
    extra=
    command -v systemctl >/dev/null 2>&1 && extra=,x-systemd.requires=systemd-modules-load.service
    tags=$(cat /sys/bus/virtio/drivers/9pnet_virtio/*/mount_tag 2>/dev/null | tr '\000' '\n')
    ok=
    for pair in home3012:root www3012:www srv3012:srv documents:documents ext3012:ext; do
      tag=${pair%%:*}; dir=/mnt/3012/${pair#*:}
      printf '%s\n' "$tags" | grep -qx "$tag" || { echo "thiếu / missing: $tag"; continue; }
      mkdir -p "$dir"
      # A tag already mounted elsewhere (Alpine's /documents) is shown here by a bind mount: virtio-9p refuses a
      # second mount of the same tag.
      prev=$(awk -v t="$tag" '$1==t && $3=="9p" {print $2; exit}' /proc/mounts)
      if [ -n "$prev" ] && [ "$prev" != "$dir" ]; then
        mountpoint -q "$dir" || mount --bind "$prev" "$dir" || { echo "lỗi gắn / mount failed: $tag"; continue; }
        ok="$ok ${pair#*:}"
        continue
      fi
      grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail$extra 0 0" >> /etc/fstab
      mountpoint -q "$dir" || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=mmap "$tag" "$dir" ||
        mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144 "$tag" "$dir" || { echo "lỗi gắn / mount failed: $tag"; continue; }
      ok="$ok ${pair#*:}"
    done
    [ -n "$ok" ] || { echo "Không có thư mục chung nào / no share mounted"; exit 1; }
    # Files on the shares belong to the iPhone: open write access for the desktop user. By hand: now, in the
    # foreground. At boot (--boot, before the login screen): in the background at the lowest priority.
    open_shares() {
      for d in /mnt/3012/root /mnt/3012/www /mnt/3012/srv; do
        mountpoint -q "$d" && nice -n 19 find "$d" -name .ssh -prune -o ! -perm -0002 -exec chmod a+rwX {} + 2>/dev/null
      done
      mkdir -p /var/lib/3012 && touch /var/lib/3012/shares-opened
    }
    if [ "${1:-}" = --boot ]; then
      ( open_shares ) </dev/null >/dev/null 2>&1 &
    else
      echo "Đang mở quyền ghi cho thư mục dự án / opening write access to the project folders…"
      open_shares
    fi
    for h in /root /home/* /etc/skel; do
      [ -d "$h" ] || continue
      ln -sfn /mnt/3012/root "$h/Cityiscoding"
      ln -sfn /mnt/3012/documents "$h/Cityiscoding-Documents"
      [ "$h" = /root ] || [ "$h" = /etc/skel ] || chown -h "$(stat -c %u:%g "$h")" "$h/Cityiscoding" "$h/Cityiscoding-Documents" 2>/dev/null
    done
    echo "Xong / done:$ok → /mnt/3012, ~/Cityiscoding (= Cityiscoding/root, như máy ảo terminal / as in the terminal VMs)"
    """# + "\n"


    /// Runs on the live ISO as root. Uses Alpine's own installer; only the answers come from Cityiscoding.
    public static func alpineInstall(publicKey: String) -> String {
        """
        #!/bin/sh
        # Cityiscoding first-run install: Alpine from the ISO onto /dev/vda (sys mode, data on disk, no swap).
        set -u
        cat > /tmp/3012-answers <<'EOF'
        KEYMAPOPTS="us us"
        HOSTNAMEOPTS=cityiscoding-vm
        DEVDOPTS=mdev
        INTERFACESOPTS="auto lo
        iface lo inet loopback

        auto eth0
        iface eth0 inet dhcp
        "
        DNSOPTS="-n 10.0.2.3"
        TIMEZONEOPTS="UTC"
        PROXYOPTS=none
        APKREPOSOPTS="-1 -c"
        USEROPTS=none
        SSHDOPTS=openssh
        NTPOPTS=none
        DISKOPTS="-m sys -s 0 /dev/vda"
        LBUOPTS=none
        APKCACHEOPTS=none
        EOF
        echo "ROOTSSHKEY=\\"\(publicKey)\\"" >> /tmp/3012-answers
        export ERASE_DISKS=/dev/vda
        setup-alpine -e -f /tmp/3012-answers || exit 1

        # Post-install on the new root filesystem.
        ROOTDEV=$(blkid | grep '^/dev/vda' | grep 'TYPE="ext4"' | cut -d: -f1 | head -n 1)
        ESPDEV=$(blkid | grep '^/dev/vda' | grep 'TYPE="vfat"' | cut -d: -f1 | head -n 1)
        [ -n "$ROOTDEV" ] || { echo "Không tìm thấy phân vùng hệ thống"; exit 2; }
        mkdir -p /tmp/r && mount "$ROOTDEV" /tmp/r || exit 3
        mkdir -p /tmp/r/root/.ssh
        grep -qF '\(publicKey)' /tmp/r/root/.ssh/authorized_keys 2>/dev/null || echo '\(publicKey)' >> /tmp/r/root/.ssh/authorized_keys
        chmod 700 /tmp/r/root/.ssh; chmod 600 /tmp/r/root/.ssh/authorized_keys
        grep -q '^ttyAMA0' /tmp/r/etc/inittab || echo 'ttyAMA0::respawn:/sbin/getty -L 0 ttyAMA0 vt100' >> /tmp/r/etc/inittab
        grep -q '^ttyAMA0$' /tmp/r/etc/securetty 2>/dev/null || echo ttyAMA0 >> /tmp/r/etc/securetty
        printf 'UseDNS no\\nAcceptEnv LANG LC_* A3012_*\\n' >> /tmp/r/etc/ssh/sshd_config
        mkdir -p /tmp/r/documents /tmp/r/opt/3012-ext
        for m in 9pnet_virtio 9p; do grep -qx "$m" /tmp/r/etc/modules || echo "$m" >> /tmp/r/etc/modules; done
        grep -q ' /documents 9p ' /tmp/r/etc/fstab || cat >> /tmp/r/etc/fstab <<'EOF'
        documents /documents 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail 0 0
        ext3012 /opt/3012-ext 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail 0 0
        EOF
        umount /tmp/r
        # UEFI fallback path, so the disk boots even if the firmware forgets its boot entry.
        if [ -n "$ESPDEV" ]; then
          mkdir -p /tmp/esp && mount "$ESPDEV" /tmp/esp && {
            F=$(find /tmp/esp -iname 'grubaa64.efi' | head -n 1)
            if [ -n "$F" ] && [ ! -e /tmp/esp/EFI/BOOT/BOOTAA64.EFI ]; then mkdir -p /tmp/esp/EFI/BOOT; cp "$F" /tmp/esp/EFI/BOOT/BOOTAA64.EFI; fi
            umount /tmp/esp
          }
        fi
        sync
        echo "Cityiscoding: cài đặt xong"
        exit 0
        """
    }

    /// Runs on the Alpine live ISO as root and writes another distribution onto /dev/vda (`LinuxDistro.Kind.helperInstaller`):
    /// the official image or root filesystem, checked against the project's checksums, then OpenSSH with this device's
    /// key, the 9p modules and the tools the hooks need, installed inside it with its own package manager (chroot; the
    /// ISO and the guest are both aarch64). The VM then boots the disk like an installed Alpine.
    public static func helperInstall(distroID: String, publicKey: String) -> String {
        let key = publicKey.replacingOccurrences(of: "'", with: "")
        let body: String
        switch distroID {
        case "openwrt-armsr": body = openwrtInstallBody
        case "void-glibc": body = voidInstallBody
        default: body = "die \"unknown system \(distroID.filter { $0.isLetter || $0.isNumber || $0 == "-" })\"\n"
        }
        return "#!/bin/sh\n# Cityiscoding first-run install: \(distroID) onto /dev/vda from the Alpine live ISO.\nset -u\nKEY='\(key)'\n"
            + helperInstallHead + body
    }

    /// Network (DHCP from QEMU) and the tools the install needs, from Alpine's repositories into the live system.
    private static let helperInstallHead = #"""
    say() { echo "Cityiscoding: $*"; }
    die() { echo "Cityiscoding: LỖI / ERROR: $*"; exit 1; }
    ip link set eth0 up 2>/dev/null
    udhcpc -i eth0 -q -t 15 -n >/dev/null 2>&1 || die "no DHCP lease on eth0"
    grep -q '^nameserver' /etc/resolv.conf 2>/dev/null || echo 'nameserver 10.0.2.3' > /etc/resolv.conf
    AV=$(cut -d. -f1,2 /etc/alpine-release)
    printf 'https://dl-cdn.alpinelinux.org/alpine/v%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/v%s/community\n' "$AV" "$AV" > /etc/apk/repositories
    say "[1/5] công cụ cài đặt / install tools"
    apk update >/dev/null 2>&1 && apk add curl sfdisk e2fsprogs e2fsprogs-extra dosfstools xz tar >/dev/null 2>&1 ||
      die "apk add failed (network?)"
    # The live kernel loads file systems on demand only for setup-alpine: BusyBox mount does not ("Invalid argument").
    for m in ext4 vfat nls_cp437 nls_iso8859-1; do modprobe "$m" 2>/dev/null; done
    T=/tmp/3012-helper; mkdir -p "$T"; R=/mnt/3012-root
    # The checksum list line of $2 (sha256sum "<hash>  <file>" / "<hash> *<file>", or BSD "SHA256 (<file>) = <hash>").
    digest_of() {
      sed -n -e "s/^\([0-9a-f]\{64\}\)[ *][ *]*$2\$/\1/p" -e "s/^SHA256 ($2) = \([0-9a-f]\{64\}\)\$/\1/p" "$1" | head -n 1
    }
    fetch() {
      curl -fL --retry 3 --retry-delay 5 -s -o "$T/$2" "$1/$2" || die "download $1/$2"
      sum=$(digest_of "$T/sums" "$2")
      [ -n "$sum" ] || die "$2 is not in the checksum list"
      echo "$sum  $T/$2" | sha256sum -c - >/dev/null 2>&1 || die "$2: checksum mismatch"
    }
    # Partitions of /dev/vda show up after a table change (mdev on the ISO).
    settle() { sleep 1; mdev -s 2>/dev/null; for i in 1 2 3 4 5 6 7 8 9 10; do [ -b /dev/vda2 ] && return 0; sleep 1; mdev -s 2>/dev/null; done; return 1; }
    enter() {
      for d in proc sys dev; do mkdir -p "$R/$d"; mount --bind "/$d" "$R/$d" || die "bind /$d"; done
      [ -e "$R/etc/resolv.conf" ] || [ -L "$R/etc/resolv.conf" ] && mv "$R/etc/resolv.conf" "$R/etc/resolv.conf.3012" 2>/dev/null
      cp /etc/resolv.conf "$R/etc/resolv.conf"
    }
    leave() {
      rm -f "$R/etc/resolv.conf"
      [ -e "$R/etc/resolv.conf.3012" ] || [ -L "$R/etc/resolv.conf.3012" ] && mv "$R/etc/resolv.conf.3012" "$R/etc/resolv.conf"
      for d in dev sys proc; do umount "$R/$d" 2>/dev/null; done
    }
    root_key() {
      mkdir -p "$R/root/.ssh" "$R/etc/ssh/authorized_keys" "$R/documents" "$R/opt/3012-ext"
      echo "$KEY" > "$R/root/.ssh/authorized_keys"; chmod 700 "$R/root/.ssh"; chmod 600 "$R/root/.ssh/authorized_keys"
      echo "$KEY" > "$R/etc/ssh/authorized_keys/root"; chmod 644 "$R/etc/ssh/authorized_keys/root"
      # Key login only; the app's environment variables; the many sessions the app opens on one connection.
      C="$R/etc/ssh/sshd_config"
      sed -i -E '/^(PermitRootLogin|PasswordAuthentication|UseDNS|AuthorizedKeysFile|MaxSessions|MaxStartups)[[:space:]]/d' "$C"
      printf 'MaxSessions 64\nMaxStartups 30:30:100\n%s' "$(cat "$C")" > "$C.3012" && mv "$C.3012" "$C"
      printf '%s\n' 'PermitRootLogin prohibit-password' 'PasswordAuthentication no' 'UseDNS no' \
        'AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u' 'AcceptEnv LANG LC_* A3012_*' >> "$C"
    }

    """#

    /// OpenWrt for ARM SystemReady: the newest stable release (`.versions.json`), its ext4 combined EFI image written onto
    /// the disk, the root partition grown to the disk, then OpenSSH instead of Dropbear, the 9p modules and the commands
    /// OpenWrt's BusyBox leaves out (nohup, base64, mountpoint, pkill) that the hooks use.
    private static let openwrtInstallBody = #"""
    B=https://downloads.openwrt.org
    REL=$(curl -fsSL --retry 3 "$B/.versions.json" | sed -n 's/.*"stable_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    [ -n "$REL" ] || die "cannot read the OpenWrt stable version"
    D="$B/releases/$REL/targets/armsr/armv8"
    IMG="openwrt-$REL-armsr-armv8-generic-ext4-combined-efi.img.gz"
    say "[2/5] OpenWrt $REL: $IMG"
    curl -fsSL --retry 3 -o "$T/sums" "$D/sha256sums" || die "download sha256sums"
    fetch "$D" "$IMG"
    # gzip warns about the padding after the image; the image itself is complete. Its partition table is checked below.
    gzip -dc "$T/$IMG" > /dev/vda 2>/dev/null; sync
    sfdisk -d /dev/vda >/dev/null 2>&1 || die "no partition table after writing the image"
    say "[3/5] phân vùng hệ thống chiếm cả ổ đĩa / root partition grown to the disk"
    sfdisk --relocate gpt-bk-std /dev/vda >/dev/null 2>&1
    echo ', +' | sfdisk -N 2 --force /dev/vda >/dev/null 2>&1 || die "cannot grow partition 2"
    settle || die "/dev/vda2 missing"
    e2fsck -fy /dev/vda2 >/dev/null 2>&1; resize2fs /dev/vda2 >/dev/null 2>&1 || die "resize2fs"
    mkdir -p "$R" && mount -t ext4 /dev/vda2 "$R" || die "mount the OpenWrt root"
    say "[4/5] OpenSSH, 9p, bash, tmux, git… (apk của OpenWrt / OpenWrt apk)"
    enter
    # Package scripts try to start services, which needs OpenWrt's procd; only the installed files matter here.
    chroot "$R" /bin/sh -c 'apk update && apk add openssh-server openssh-sftp-server openssh-keygen kmod-fs-9p kmod-9pvirtio       coreutils coreutils-nohup coreutils-base64 coreutils-stat mount-utils procps-ng-pkill procps-ng-ps bash tmux sudo       ca-certificates curl git git-http rsync socat less findutils grep sed tar gzip' > "$T/apk.log" 2>&1
    # coreutils-* and mount-utils put the program in /usr/libexec/<name>-<package>; /usr/bin/<name> is an
    # "alternatives" link their install scripts make, which does not happen in a chroot. Link what is missing.
    for c in nohup base64 stat mountpoint pkill; do
      chroot "$R" /bin/sh -c "command -v $c" >/dev/null 2>&1 && continue
      f=$(ls "$R"/usr/libexec/"$c"-* 2>/dev/null | head -n 1)
      [ -n "$f" ] && ln -sf "/usr/libexec/${f##*/}" "$R/usr/bin/$c"
    done
    for c in sshd nohup base64 tmux git bash; do
      chroot "$R" /bin/sh -c "command -v $c" >/dev/null 2>&1 || { tail -n 20 "$T/apk.log"; leave; die "missing $c after apk add"; }
    done
    # kmod-fs-9p: the module (possibly compressed) or its autoload entry.
    find "$R/lib/modules" -name '9p.ko*' 2>/dev/null | grep -q . || grep -rqsx '9p' "$R/etc/modules.d" ||
      { find "$R/lib/modules" -maxdepth 2 | head -n 20; ls "$R/etc/modules.d" 2>&1 | head; leave; die "9p module missing"; }
    leave
    root_key
    mkdir -p "$R/etc/dropbear"; echo "$KEY" > "$R/etc/dropbear/authorized_keys"; chmod 600 "$R/etc/dropbear/authorized_keys"
    # First boot (uci-defaults run before networking): DHCP from QEMU instead of the router's 192.168.1.1, no DHCP
    # server, OpenSSH on port 22 instead of Dropbear, UTC, the app's hostname.
    cat > "$R/etc/uci-defaults/99-cityiscoding" <<'EOF'
    uci -q batch <<'UCI'
    set network.lan.proto='dhcp'
    delete network.lan.ipaddr
    delete network.lan.netmask
    delete network.lan.ip6assign
    set dhcp.lan.ignore='1'
    set system.@system[0].hostname='cityiscoding-vm'
    set system.@system[0].zonename='UTC'
    UCI
    uci commit network; uci commit dhcp; uci commit system
    /etc/init.d/dropbear disable 2>/dev/null; /etc/init.d/dropbear stop 2>/dev/null
    /etc/init.d/sshd enable 2>/dev/null
    exit 0
    EOF
    [ -e "$R/etc/rc.d/S50sshd" ] || ln -sf ../init.d/sshd "$R/etc/rc.d/S50sshd" 2>/dev/null
    # OpenWrt's GRUB waits 5 s at every boot.
    mkdir -p /mnt/3012-esp && mount -t vfat /dev/vda1 /mnt/3012-esp 2>/dev/null && {
      find /mnt/3012-esp -name grub.cfg -exec sed -i 's/set timeout="[0-9]*"/set timeout="0"/' {} \;
      umount /mnt/3012-esp
    }
    say "[5/5] xong / done"
    sync; umount "$R"
    exit 0
    """#

    /// Void Linux (glibc, runit, xbps): the newest official aarch64 ROOTFS on a fresh GPT disk (EFI system partition +
    /// ext4), then the kernel, GRUB and OpenSSH from xbps inside it; sshd, dhcpcd and a serial login as runit services.
    private static let voidInstallBody = #"""
    B=https://repo-default.voidlinux.org/live/current
    curl -fsSL --retry 3 -o "$T/sums" "$B/sha256sum.txt" || die "download sha256sum.txt"
    F=$(grep -o 'void-aarch64-ROOTFS-[0-9]*\.tar\.xz' "$T/sums" | sort -u | tail -n 1)
    [ -n "$F" ] || die "no aarch64 ROOTFS in sha256sum.txt"
    say "[2/5] Void Linux: $F"
    fetch "$B" "$F"
    say "[3/5] phân vùng / partitions"
    printf 'label: gpt\nsize=256MiB, type=uefi\ntype=linux\n' | sfdisk --force /dev/vda >/dev/null 2>&1 || die "sfdisk"
    settle || die "/dev/vda2 missing"
    mkfs.vfat -F 32 -n EFI /dev/vda1 >/dev/null 2>&1 || die "mkfs.vfat"
    mkfs.ext4 -F -q -L void /dev/vda2 || die "mkfs.ext4"
    mkdir -p "$R" && mount -t ext4 /dev/vda2 "$R" || die "mount the root"
    tar -xJpf "$T/$F" -C "$R" || die "unpack the ROOTFS"
    mkdir -p "$R/boot/efi" && mount -t vfat /dev/vda1 "$R/boot/efi" || die "mount the EFI partition"
    say "[4/5] kernel, GRUB, OpenSSH, bash, tmux, git… (xbps)"
    enter
    chroot "$R" /bin/sh -c 'xbps-install -Syu xbps && xbps-install -yu && xbps-install -y linux grub-arm64-efi openssh dhcpcd       bash tmux sudo git curl ca-certificates rsync socat less e2fsprogs dosfstools procps-ng psmisc iproute2 iputils kmod eudev dracut'       > "$T/xbps.log" 2>&1 || { tail -n 20 "$T/xbps.log"; leave; die "xbps-install failed"; }
    UUID_ROOT=$(blkid -s UUID -o value /dev/vda2); UUID_EFI=$(blkid -s UUID -o value /dev/vda1)
    printf 'UUID=%s / ext4 defaults 0 1\nUUID=%s /boot/efi vfat defaults 0 2\n' "$UUID_ROOT" "$UUID_EFI" > "$R/etc/fstab"
    sed -i -E 's/^#?GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=ttyAMA0 loglevel=4 quiet"/' "$R/etc/default/grub"
    sed -i -E 's/^#?GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' "$R/etc/default/grub"
    chroot "$R" /bin/sh -c 'grub-install --target=arm64-efi --efi-directory=/boot/efi --removable --no-nvram &&
      grub-mkconfig -o /boot/grub/grub.cfg && xbps-reconfigure -fa' >> "$T/xbps.log" 2>&1 ||
      { tail -n 20 "$T/xbps.log"; leave; die "GRUB / reconfigure failed"; }
    [ -e "$R/boot/efi/EFI/BOOT/BOOTAA64.EFI" ] || { leave; die "no EFI/BOOT/BOOTAA64.EFI"; }
    # aarch64 kernels are vmlinux-<version> (or Image) rather than vmlinuz.
    { ls "$R"/boot/vmlinu[xz]-* || ls "$R"/boot/Image*; } >/dev/null 2>&1 || { ls -la "$R/boot"; leave; die "no kernel installed"; }
    grep -q '^[[:space:]]*linux' "$R/boot/grub/grub.cfg" 2>/dev/null || { leave; die "GRUB found no kernel"; }
    leave
    root_key
    echo cityiscoding-vm > "$R/etc/hostname"
    for s in sshd dhcpcd agetty-ttyAMA0; do [ -d "$R/etc/sv/$s" ] && ln -sf "/etc/sv/$s" "$R/etc/runit/runsvdir/default/$s"; done
    printf '9pnet_virtio\n9p\n' > "$R/etc/modules-load.d/3012.conf"
    say "[5/5] xong / done"
    sync; umount "$R/boot/efi"; umount "$R"
    exit 0
    """#

    /// Everything the app keeps up to date inside the VM; runs over SSH after every boot and is idempotent.
    /// `vmName` picks the system folders older builds had moved out of this VM's disk.
    public static func hooks(vmName: String) -> String {
        let safe = vmName.filter { $0.isLetter || $0.isNumber || "-_ .".contains($0) }
        let body: String = hooksShares
            + hooksFastBoot
            + hooksProfile
            + "cat > /usr/local/bin/xdg-open <<'A3012_XDG'\n" + xdgOpen + "\nA3012_XDG\n"
            + "cat > /usr/local/sbin/cityiscoding-node-setup <<'A3012_NODE'\n" + nodeSetup + "\nA3012_NODE\n"
            + "cat > /usr/local/sbin/cityiscoding-node-deps <<'A3012_DEPS'\n" + nodeDeps + "\nA3012_DEPS\n"
            + "chmod 755 /usr/local/bin/xdg-open /usr/local/sbin/cityiscoding-node-setup /usr/local/sbin/cityiscoding-node-deps\n"
            + "cat > /usr/local/sbin/cityiscoding-mirror <<'A3012_MIRROR'\n" + systemMirror + "\nA3012_MIRROR\n"
            + "chmod 755 /usr/local/sbin/cityiscoding-mirror\n"
            + "mkdir -p /usr/local/bin\ncat > /usr/local/bin/lightpanda <<'A3012_LIGHTPANDA'\n" + lightpanda + "\nA3012_LIGHTPANDA\n"
            + "chmod 755 /usr/local/bin/lightpanda\n"
            + GuestToolScripts.install(GuestToolScripts.claudeInstall, at: "/usr/local/sbin/cityiscoding-claude-install", tag: "A3012_CLAUDE_INSTALL")
            + "if ! grep -q '\(GuestToolScripts.claudeWrapperMarker)' /usr/local/sbin/claude 2>/dev/null; then\n"
            + GuestToolScripts.removeNpmClaude + "\n"
            + GuestToolScripts.install(GuestToolScripts.claudeWrapper, at: "/usr/local/sbin/claude", tag: "A3012_CLAUDE")
            + "fi\n"
            // Debian / Ubuntu are told by dpkg (Alpine gets an apt-get shim from these hooks): OpenWrt's apk and Void's xbps
            // are the real package managers there, with no apt helpers and no shim over them.
            + "if command -v dpkg >/dev/null 2>&1; then\n"
            + GuestToolScripts.install(GuestToolScripts.aptHeal, at: "/usr/local/sbin/cityiscoding-apt-heal", tag: "A3012_APT_HEAL")
            + GuestToolScripts.install(GuestToolScripts.nodeLTS, at: "/usr/local/sbin/cityiscoding-node-lts", tag: "A3012_NODE_LTS")
            // Machines installed before this fix: point their sources where the files are.
            + "/usr/local/sbin/cityiscoding-apt-heal --sources-only\n"
            + "fi\n"
            + "if [ \"$OS_ID\" = alpine ]; then\n"
            + "mkdir -p /usr/local/bin\ncat > /usr/local/bin/apt <<'A3012_APT'\n" + aptOnAlpine + "\nA3012_APT\n"
            + "chmod 755 /usr/local/bin/apt; ln -sf /usr/local/bin/apt /usr/local/bin/apt-get\n"
            + "elif command -v dpkg >/dev/null 2>&1; then\n"
            + "cat > /usr/local/bin/apk <<'A3012_APK'\n" + apkOnDebian + "\nA3012_APK\n"
            + "chmod 755 /usr/local/bin/apk\n"
            + "fi\n"
            + hooksSystem
        // Changes whenever the app sends different hooks (another app version or VM name): see hooksFastBoot.
        return "A3012_VM_NAME='\(safe)'\nA3012_HOOKS_ID='\(stableID(safe + "\n" + body))'\n\n" + body
    }

    /// FNV-1a (64 bit) of `text`: the same on every launch and platform (`hashValue` is seeded per process).
    static func stableID(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// After a full run with the same hooks, a boot (the app reopened, the VM restarted) only needs the shares mounted
    /// and the per-boot pieces started: the helper scripts, settings and one-time conversions are already there, and
    /// re-checking them took hundreds of emulated commands (10–40 s) before the terminal could open.
    private static let hooksFastBoot = #"""
    if [ -n "$A3012_FAST" ]; then
      if awk '$2=="/tmp" && $3=="tmpfs" {f=1} END {exit !f}' /proc/mounts; then mount -o remount,size=2G /tmp 2>/dev/null; fi
      [ -f /var/swapfile ] && ! grep -q '^/var/swapfile' /proc/swaps && swapon /var/swapfile 2>/dev/null
      if [ ! -f /run/3012-mirror.pid ] || ! kill -0 "$(cat /run/3012-mirror.pid 2>/dev/null)" 2>/dev/null; then
        nohup sh -c 'sleep 60; while :; do nice -n 19 /usr/local/sbin/cityiscoding-mirror; sleep 600; done' </dev/null >/dev/null 2>&1 &
        echo $! > /run/3012-mirror.pid
      fi
      echo hooks-ok
      exit 0
    fi

    """#

    private static let hooksShares = #"""
    set -u
    OS_ID=$(. /etc/os-release 2>/dev/null; echo "${ID:-alpine}")
    # Same hooks as the last full run and its results still in place: this boot takes the fast path (hooksFastBoot).
    A3012_FAST=
    if [ "$(cat /var/lib/3012/hooks.id 2>/dev/null)" = "${A3012_HOOKS_ID:-none}" ] && [ -s /etc/profile.d/3012.sh ] &&
       grep -q '^MaxSessions 64' /etc/ssh/sshd_config 2>/dev/null; then A3012_FAST=1; fi
    # OpenWrt's BusyBox has no mountpoint applet.
    command -v mountpoint >/dev/null 2>&1 || mountpoint() {
      [ "$1" = -q ] && shift
      awk -v d="$1" '$2 == d { f = 1 } END { exit !f }' /proc/mounts
    }
    reload_sshd() {
      {
        if command -v systemctl >/dev/null 2>&1 && { systemctl reload ssh || systemctl reload sshd; }; then :
        elif command -v rc-service >/dev/null 2>&1 && rc-service sshd reload; then :
        elif [ -x /etc/init.d/sshd ] && /etc/init.d/sshd reload; then :
        elif command -v sv >/dev/null 2>&1 && sv hup sshd; then :
        else
          # sshd not run by its service (DietPi's first boot leaves ssh.service inactive): the reload above did nothing,
          # so the daemon kept a configuration without /etc/ssh/authorized_keys and refused the app's key once /root
          # became the iPhone folder. Signal the listener (the oldest sshd; sessions are sshd-session or younger).
          pkill -HUP -o -x sshd || kill -HUP "$(cat /run/sshd.pid 2>/dev/null)"
        fi
      } >/dev/null 2>&1
      # The listener re-executes itself: a connection in that instant is dropped. Give it a moment.
      sleep 1
    }
    # OpenSSH 9.8+ (Alpine 3.21+, Debian 13 / DietPi trixie) blocks a source address for a while after unauthenticated,
    # failed or abnormally ended connections (PerSourcePenalties). Every connection from the app comes from QEMU's
    # 10.0.2.2, and the app polls sshd while the VM boots and reloads it below: new connections were refused, which
    # showed as "NIOConnectionError" and as shared folders that never became ready. Exempt QEMU's network and loopback,
    # first (before any reload), only where sshd knows the option, and keep the old file if sshd rejects the new one.
    SSHD_BIN=$(command -v sshd || echo /usr/sbin/sshd)
    if [ -z "$A3012_FAST" ] && ! grep -qi '^PerSourcePenaltyExemptList' /etc/ssh/sshd_config 2>/dev/null &&
       { "$SSHD_BIN" -T 2>/dev/null | grep -qi '^persourcepenalt' || grep -aqi persourcepenaltyexemptlist "$SSHD_BIN" 2>/dev/null; }; then
      cp /etc/ssh/sshd_config /etc/ssh/sshd_config.3012bak
      sed -i '1i PerSourcePenaltyExemptList 10.0.2.0/24,127.0.0.0/8' /etc/ssh/sshd_config
      if "$SSHD_BIN" -t 2>/dev/null; then reload_sshd; else mv /etc/ssh/sshd_config.3012bak /etc/ssh/sshd_config; fi
      rm -f /etc/ssh/sshd_config.3012bak
    fi
    for m in 9pnet_virtio 9p; do modprobe "$m" 2>/dev/null; done
    # Older builds shared /etc, /opt, /var, /root, /home and /workspace; their fstab lines must go
    # (projects now live directly in /root, which the hooks below mount).
    if [ -z "$A3012_FAST" ] && grep -qE '^(lroot|lhome|letc|lopt|lvar|workspace)[[:space:]]' /etc/fstab 2>/dev/null; then
      sed -i -E '/^(lroot|lhome|letc|lopt|lvar|workspace)[[:space:]]/d' /etc/fstab
    fi
    # cache=mmap lets tools map files on the shares (SQLite WAL, bundlers); changes still show on the iPhone at once.
    [ -z "$A3012_FAST" ] && sed -i -E '/[[:space:]]9p[[:space:]]/ s/cache=none/cache=mmap/' /etc/fstab 2>/dev/null
    tags=$(cat /sys/bus/virtio/drivers/9pnet_virtio/*/mount_tag 2>/dev/null | tr '\000' '\n')
    has_tag() { printf '%s\n' "$tags" | grep -qx "$1"; }
    share() {
      has_tag "$1" || return 1
      mkdir -p "$2"
      mountpoint -q "$2" && return 0
      mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=mmap "$1" "$2" 2>/dev/null ||
        mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=none "$1" "$2"
    }
    share documents /documents
    share ext3012 /opt/3012-ext
    if [ -d /opt/3012-ext/.host/app ]; then
      mkdir -p /usr/share/cursor/resources
      ln -sfn /opt/3012-ext/.host/app /usr/share/cursor/resources/app
    fi
    mkdir -p /var/lib/3012
    # Files made in /workspace or /documents while the shares did not work stayed on the VM disk, hidden under the
    # mount now: copy them into the shared folder once ("tu-may-ao"). The disk copy is kept.
    mkdir -p /mnt/3012-rootfs
    if [ -z "$A3012_FAST" ] && mount -o bind / /mnt/3012-rootfs 2>/dev/null; then
      for d in documents; do
        mountpoint -q "/$d" || continue
        [ -e "/var/lib/3012/recovered-$d" ] && continue
        src=/mnt/3012-rootfs/$d
        if [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ]; then
          mkdir -p "/$d/tu-may-ao" && cp -R "$src"/. "/$d/tu-may-ao"/ 2>/dev/null && touch "/var/lib/3012/recovered-$d"
        else
          touch "/var/lib/3012/recovered-$d"
        fi
      done
      umount /mnt/3012-rootfs 2>/dev/null
    fi
    # The VM's home (~) is the iPhone folder Cityiscoding/root. sshd must keep accepting the app's key: files on the share
    # are not owned by root, so the key also lives in /etc/ssh/authorized_keys/root.
    if has_tag home3012 && ! mountpoint -q /root; then
      mkdir -p /etc/ssh/authorized_keys
      [ -s /root/.ssh/authorized_keys ] && cat /root/.ssh/authorized_keys >> /etc/ssh/authorized_keys/root
      if [ -s /etc/ssh/authorized_keys/root ]; then
        sort -u /etc/ssh/authorized_keys/root -o /etc/ssh/authorized_keys/root
        chmod 755 /etc/ssh/authorized_keys; chmod 644 /etc/ssh/authorized_keys/root
        SSHD=$(command -v sshd || echo /usr/sbin/sshd)
        if [ -z "$A3012_FAST" ] && ! "$SSHD" -T 2>/dev/null | grep -i '^authorizedkeysfile' | grep -q '/etc/ssh/authorized_keys/%u'; then
          sed -i '/^AuthorizedKeysFile/d' /etc/ssh/sshd_config
          sed -i '1i AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u' /etc/ssh/sshd_config
          reload_sshd
        fi
        if [ ! -e /var/lib/3012/home-seeded ]; then
          # First time on this VM: copy its own files into the shared home without replacing anything there.
          # Best effort: one file that cannot be copied (socket, odd name) used to keep /root off the iPhone for good.
          mkdir -p /mnt/3012-home
          if mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=mmap home3012 /mnt/3012-home 2>/dev/null; then
            for f in /root/* /root/.[!.]* /root/..?*; do
              [ -e "$f" ] || [ -L "$f" ] || continue
              n=${f##*/}
              case "$n" in .npm|.cache|.3012-claude|.vscode-server|workspace) continue ;; esac
              [ -e "/mnt/3012-home/$n" ] || [ -L "/mnt/3012-home/$n" ] || cp -R -P "$f" /mnt/3012-home/ 2>/dev/null
            done
            umount /mnt/3012-home
            touch /var/lib/3012/home-seeded
          fi
        fi
        share home3012 /root
      fi
    fi
    # /home and /var/www are the iPhone folders Cityiscoding/home and Cityiscoding/var/www. What the VM disk already
    # had there is copied in once (best effort, nothing replaced), then the folder is mounted on top.
    share_seeded() {
      has_tag "$1" || return 0
      mountpoint -q "$2" && return 0
      mkdir -p "$2" /var/lib/3012
      if [ ! -e "/var/lib/3012/seeded-$1" ]; then
        mkdir -p /mnt/3012-seed
        if mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=mmap "$1" /mnt/3012-seed 2>/dev/null; then
          for f in "$2"/* "$2"/.[!.]* "$2"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            n=${f##*/}
            [ -e "/mnt/3012-seed/$n" ] || [ -L "/mnt/3012-seed/$n" ] || cp -R -P "$f" /mnt/3012-seed/ 2>/dev/null
          done
          umount /mnt/3012-seed
          touch "/var/lib/3012/seeded-$1"
        fi
      fi
      share "$1" "$2"
    }
    share_seeded syshome3012 /home
    share_seeded www3012 /var/www
    share_seeded srv3012 /srv
    # There is no workspace folder any more: projects are /root/<repo>. /workspace stays only as a link to /root so
    # old scripts and extensions keep working. Files an old VM kept on its own disk under /workspace are copied
    # into /root/tu-may-ao once (the disk copy is kept until that succeeded).
    if mountpoint -q /root && [ ! -L /workspace ]; then
      mountpoint -q /workspace && umount -l /workspace 2>/dev/null
      if [ -d /workspace ] && ! mountpoint -q /workspace; then
        if [ -n "$(ls -A /workspace 2>/dev/null)" ]; then
          mkdir -p /root/tu-may-ao && cp -R /workspace/. /root/tu-may-ao/ 2>/dev/null && rm -rf /workspace
        else
          rmdir /workspace 2>/dev/null
        fi
      fi
      [ -e /workspace ] || ln -s /root /workspace
    fi
    # System folders an older build had moved to the iPhone: give back what is missing (never overwrite).
    rec="/root/.cityiscoding-recovered/$A3012_VM_NAME"
    # busybox `cp -n` skips whole folders that already exist, so files are copied one by one.
    copy_missing() {
      [ -d "$1" ] || return 0
      (cd "$1" && find . -type f -o -type l) | while IFS= read -r f; do
        f=${f#./}
        [ -e "$2/$f" ] || [ -L "$2/$f" ] && continue
        mkdir -p "$2/$(dirname "$f")" && cp -P "$1/$f" "$2/$f" 2>/dev/null
      done
    }
    if [ "$OS_ID" = alpine ] && mountpoint -q /root && [ -d "$rec" ] && [ ! -e /var/lib/3012/system-restored ]; then
      # Only packages really installed on this disk go back into world: an unknown name would break every apk command.
      if [ -f "$rec/etc/apk/world" ] && [ -f /etc/apk/world ]; then
        while IFS= read -r p || [ -n "$p" ]; do
          [ -n "$p" ] || continue
          grep -qxF "$p" /etc/apk/world && continue
          apk info -e "${p%%[<>=~@]*}" >/dev/null 2>&1 && echo "$p" >> /etc/apk/world
        done < "$rec/etc/apk/world"
      fi
      for f in passwd group shadow; do
        [ -f "$rec/etc/$f" ] || continue
        awk -F: 'NR==FNR { seen[$1]=1; print; next } !($1 in seen)' "/etc/$f" "$rec/etc/$f" > "/tmp/3012-$f" &&
          cat "/tmp/3012-$f" > "/etc/$f"
        rm -f "/tmp/3012-$f"
      done
      copy_missing "$rec/etc" /etc
      copy_missing "$rec/home" /home
      if [ -d "$rec/opt" ]; then
        for e in "$rec"/opt/*; do
          [ -d "$e" ] && [ "${e##*/}" != 3012-ext ] && copy_missing "$e" "/opt/${e##*/}"
          [ -f "$e" ] && [ ! -e "/opt/${e##*/}" ] && cp -P "$e" /opt/ 2>/dev/null
        done
      fi
      if [ -d "$rec/var" ]; then
        for e in "$rec"/var/*; do
          case "${e##*/}" in cache|tmp|run|lock|empty|log) continue ;; esac
          [ -d "$e" ] && copy_missing "$e" "/var/${e##*/}"
        done
      fi
      touch /var/lib/3012/system-restored
    fi
    # Files on the shares belong to the iPhone user, not root: let git work there.
    if [ -z "$A3012_FAST" ] && command -v git >/dev/null 2>&1 && ! git config --system --get-all safe.directory 2>/dev/null | grep -qx '\*'; then
      git config --system --add safe.directory '*'
    fi

    """#

    private static let hooksProfile = #"""
    mkdir -p /etc/profile.d /usr/local/sbin /root/.3012-claude /var/cache/npm /var/cache/pip /var/cache/xdg
    cat > /etc/profile.d/3012.sh <<'A3012_PROFILE'
    # Cityiscoding: terminal tabs open in the folder the app asked for.
    PS1='\[\033]7;file://localhost${PWD}\007\]\[\033[1;32m\]cityiscoding\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
    # bash dotfiles often replace PS1; keep reporting the folder to the app anyway.
    # History goes to ~/.bash_history (the iPhone folder) after every command: it survives the app being closed and
    # is the same in every VM.
    [ -n "${BASH_VERSION:-}" ] && { shopt -s histappend; PROMPT_COMMAND='history -a; printf "\033]7;file://localhost%s\007" "$PWD"'; }
    if [ -n "${A3012_CWD:-}" ] && [ -d "$A3012_CWD" ]; then cd "$A3012_CWD"; else cd /root 2>/dev/null; fi
    [ -f /etc/alpine-release ] && export USE_BUILTIN_RIPGREP=0
    # Caches stay on the VM disk (fast) even when /root is a folder on the iPhone.
    export npm_config_cache=/var/cache/npm PIP_CACHE_DIR=/var/cache/pip XDG_CACHE_HOME=/var/cache/xdg
    # Chrome has no Linux ARM64 download: puppeteer uses the distribution's Chromium (cityiscoding-node-deps chromium).
    export PUPPETEER_SKIP_DOWNLOAD=1 PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=1
    for b in /usr/bin/chromium-browser /usr/bin/chromium; do
      [ -x "$b" ] && export PUPPETEER_EXECUTABLE_PATH="$b" CHROME_BIN="$b"
    done
    # CLIs that open a browser (sign-in pages) ask the Cityiscoding terminal to open Safari on the iPhone.
    export BROWSER=/usr/local/bin/xdg-open
    # Claude Code's config and login on the VM disk when /root is the iPhone folder (same as the app uses).
    if awk '$2=="/root" && $3=="9p" {f=1} END {exit !f}' /proc/mounts 2>/dev/null; then export CLAUDE_CONFIG_DIR=/var/lib/cityiscoding-home/.claude; fi
    # The accounts chosen in the app.
    \#(AgentAccountStorage.profileScript())
    # Terminal tabs live in tmux sessions named by the app: their processes survive a dropped SSH connection,
    # the app going to the background and closing/reopening the tab view; closing the tab ends the session.
    if [ -n "${A3012_TMUX:-}" ] && [ -z "${TMUX:-}" ] && [ -t 0 ] && command -v tmux >/dev/null 2>&1; then
      exec tmux -u new-session -A -s "$A3012_TMUX" -c "$PWD"
    fi
    A3012_PROFILE
    cat > /etc/tmux.conf <<'A3012_TMUXCONF'
    # Cityiscoding: tmux only keeps terminal tabs alive; the app's own terminal does scrollback, selection and keys.
    set -g status off
    set -g mouse off
    set -g history-limit 20000
    set -g default-terminal "screen-256color"
    set -s escape-time 0
    set -g set-titles off
    set -g destroy-unattached off
    setw -g aggressive-resize on
    set -ga terminal-overrides ',xterm*:smcup@:rmcup@'
    # Let "open in browser" requests (OSC 777) and clipboard copies (OSC 52) reach the app's terminal.
    set -g allow-passthrough on
    set -g set-clipboard on
    A3012_TMUXCONF

    """#

    private static let xdgOpen = #"""
    #!/bin/sh
    # cityiscoding-open v1: asks the Cityiscoding terminal (on the iPhone) to open the URL in Safari.
    url="$1"
    [ -n "$url" ] || exit 1
    seq=$(printf '\033]777;cityiscoding-open;%s\007' "$url")
    [ -n "${TMUX:-}" ] && seq=$(printf '\033Ptmux;\033%s\033\\' "$seq")
    for t in /dev/tty "/proc/$PPID/fd/1" "/proc/$PPID/fd/2"; do
      if [ -w "$t" ] && { printf '%s' "$seq" > "$t"; } 2>/dev/null; then exit 0; fi
    done
    printf '%s' "$seq"
    """#

    /// npm tuned for a slow emulated CPU on a mobile network (run again once npm exists).
    private static let nodeSetup = #"""
    #!/bin/sh
    command -v npm >/dev/null 2>&1 || exit 0
    [ -e /var/lib/3012/npm-config-v2 ] && exit 0
    # A single fetch is capped at 2 minutes (was 15) so one stalled download retries instead of freezing the install;
    # progress bars are turned off because drawing them on an emulated CPU is itself slow, and prefer-offline reuses
    # the cache. audit/fund/update-notifier network round-trips stay off.
    npm config set --location=global fetch-retries=5 fetch-retry-mintimeout=10000 \
      fetch-retry-maxtimeout=60000 fetch-timeout=120000 progress=false prefer-offline=true \
      audit=false fund=false update-notifier=false &&
      mkdir -p /var/lib/3012 && rm -f /var/lib/3012/npm-config-v1 && touch /var/lib/3012/npm-config-v2
    """#

    /// Compilers and headers native npm modules (node-gyp, canvas, sharp, bcrypt…) need; `chromium` adds a browser.
    private static let nodeDeps = #"""
    #!/bin/sh
    # cityiscoding-node-deps [chromium]
    ID=$(. /etc/os-release 2>/dev/null; echo "${ID:-alpine}")
    if [ "$ID" = alpine ]; then
      apk --wait 900 add --no-cache nodejs npm build-base python3 py3-setuptools pkgconf git nodejs-dev libc6-compat \
        cairo-dev pango-dev jpeg-dev giflib-dev librsvg-dev pixman-dev || exit 1
      [ "${1:-}" = chromium ] && { apk --wait 900 add --no-cache chromium nss freetype harfbuzz ttf-freefont || exit 1; }
    else
      export DEBIAN_FRONTEND=noninteractive
      if [ -x /usr/local/sbin/cityiscoding-apt-heal ]; then /usr/local/sbin/cityiscoding-apt-heal; else apt-get -o DPkg::Lock::Timeout=900 update; fi
      [ -x /usr/local/sbin/cityiscoding-node-lts ] && /usr/local/sbin/cityiscoding-node-lts
      node_pkgs="nodejs npm libnode-dev"
      [ -x /opt/cityiscoding-node/bin/node ] && node_pkgs=
      apt-get -o DPkg::Lock::Timeout=900 install -y $node_pkgs build-essential python3 python3-setuptools pkg-config git \
        libcairo2-dev libpango1.0-dev libjpeg-dev libgif-dev librsvg2-dev libpixman-1-dev || exit 1
      if [ "${1:-}" = chromium ]; then
        apt-get -o DPkg::Lock::Timeout=900 install -y chromium || echo "Ubuntu chỉ có chromium qua snap: dùng Debian cho puppeteer." >&2
      fi
    fi
    /usr/local/sbin/cityiscoding-node-setup
    """#

    /// `apt` / `apt-get` on Alpine, translated to apk.
    private static let aptOnAlpine = #"""
    #!/bin/sh
    # cityiscoding-apt v1: apt on Alpine is apk underneath (common Debian package names are translated).
    map() {
      case "$1" in
        build-essential) echo build-base ;;
        python3-pip) echo py3-pip ;;
        python3-venv|virtualenv) echo py3-virtualenv ;;
        python3-setuptools) echo py3-setuptools ;;
        python-is-python3) echo python3 ;;
        pkg-config) echo pkgconf ;;
        libssl-dev) echo openssl-dev ;;
        golang-go|golang) echo go ;;
        default-jdk) echo openjdk17-jdk ;;
        openssh-server) echo openssh ;;
        libcairo2-dev) echo cairo-dev ;;
        libpango1.0-dev) echo pango-dev ;;
        libjpeg-dev) echo jpeg-dev ;;
        libgif-dev) echo giflib-dev ;;
        librsvg2-dev) echo librsvg-dev ;;
        dnsutils) echo bind-tools ;;
        sqlite3) echo sqlite ;;
        xz-utils) echo xz ;;
        chromium-browser) echo chromium ;;
        ninja-build) echo samurai ;;
        libnode-dev) echo nodejs-dev ;;
        lsb-release|apt-transport-https|software-properties-common) echo - ;;
        *) echo "$1" ;;
      esac
    }
    cmd=; names=
    for a in "$@"; do
      case "$a" in
        -*) ;;
        *) if [ -z "$cmd" ]; then cmd=$a; else names="$names $a"; fi ;;
      esac
    done
    mapped() {
      for n in $names; do
        n=${n%%=*}; m=$(map "$n")
        [ "$m" = - ] || printf '%s ' "$m"
      done
    }
    case "$cmd" in
      update) exec apk --wait 900 update ;;
      upgrade|full-upgrade|dist-upgrade) apk --wait 900 update && exec apk --wait 900 upgrade ;;
      install|reinstall) pkgs=$(mapped); [ -n "$pkgs" ] || exit 0; exec apk --wait 900 add $pkgs ;;
      remove|purge) pkgs=$(mapped); [ -n "$pkgs" ] || exit 0; exec apk --wait 900 del $pkgs ;;
      autoremove|clean|autoclean) exit 0 ;;
      search) exec apk search $names ;;
      show) exec apk info -a $names ;;
      list) exec apk list $names ;;
      *) echo "apt (Alpine): hỗ trợ update, upgrade, install, remove, search, show, list (hoặc dùng apk)." >&2; exit 1 ;;
    esac
    """#

    /// Alpine-style `apk` on Debian / Ubuntu so app features and scripts written for Alpine work there too.
    private static let apkOnDebian = #"""
    #!/bin/sh
    # cityiscoding-apk v2: apk on Debian/Ubuntu is apt/dpkg underneath (Alpine package names are translated).
    export DEBIAN_FRONTEND=noninteractive
    APT="apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Use-Pty=0"
    map() {
      case "$1" in
        build-base) echo build-essential ;;
        linux-headers) echo linux-libc-dev ;;
        pkgconf) echo pkg-config ;;
        samurai) echo ninja-build ;;
        py3-pip) echo python3-pip ;;
        py3-virtualenv) echo python3-venv ;;
        py3-setuptools) echo python3-setuptools ;;
        py3-wheel) echo python3-wheel ;;
        py3-pytest) echo python3-pytest ;;
        py3-requests) echo python3-requests ;;
        py3-yaml) echo python3-yaml ;;
        py3-flake8) echo flake8 ;;
        py3-mypy) echo mypy ;;
        openssl-dev) echo libssl-dev ;;
        sqlite) echo sqlite3 ;;
        xz) echo xz-utils ;;
        bind-tools) echo bind9-dnsutils ;;
        util-linux-misc) echo "bsdutils util-linux" ;;
        libstdc++) echo libstdc++6 ;;
        libgcc) echo libgcc-s1 ;;
        icu-libs|ada-libs|libc6-compat|gcompat) echo - ;;
        nodejs-dev) echo libnode-dev ;;
        yarn) echo yarnpkg ;;
        go) echo golang-go ;;
        ruby-bundler) echo ruby-bundler ;;
        php83) echo php-cli ;;
        php83-mbstring) echo php-mbstring ;;
        php83-curl) echo php-curl ;;
        php83-xml|php83-dom) echo php-xml ;;
        php83-*) echo - ;;
        clang-extra-tools) echo clang-format ;;
        ctags) echo universal-ctags ;;
        typescript) echo node-typescript ;;
        rust) echo rustc ;;
        openjdk17-jdk) echo default-jdk ;;
        fd) echo fd-find ;;
        cairo-dev) echo libcairo2-dev ;;
        pango-dev) echo libpango1.0-dev ;;
        jpeg-dev) echo libjpeg-dev ;;
        giflib-dev) echo libgif-dev ;;
        librsvg-dev) echo librsvg2-dev ;;
        pixman-dev) echo libpixman-1-dev ;;
        openssh) echo openssh-server ;;
        shadow) echo passwd ;;
        github-cli) echo gh ;;
        *) echo "$1" ;;
      esac
    }
    base() { n=${1%%@*}; n=${n%%=*}; n=${n%%<*}; n=${n%%>*}; n=${n%%~*}; printf '%s' "$n"; }
    installed() {
      # The official Node.js build (old distros) stands in for the distribution's Node packages.
      if [ -x /opt/cityiscoding-node/bin/node ]; then
        case "$1" in nodejs|npm|libnode-dev|yarnpkg|node-typescript) return 0 ;; esac
      fi
      dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null | grep -qx installed
    }
    STAMP=/var/lib/apt/3012-updated
    do_update() {
      if [ -x /usr/local/sbin/cityiscoding-apt-heal ]; then /usr/local/sbin/cityiscoding-apt-heal; else $APT update; fi
    }
    have_lists() { ls /var/lib/apt/lists/*_Packages* >/dev/null 2>&1; }
    # `apt-cache show` also succeeds for a name that is only referred to (ruff on Debian 13): it was not reported as
    # missing, so one such name failed the whole batch. A virtual name with one provider still installs.
    installable() {
      c=$(LC_ALL=C apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: *//p')
      case "$c" in ""|"(none)") $APT install -s "$1" >/dev/null 2>&1 ;; *) return 0 ;; esac
    }
    updated_now=
    refresh() {
      if [ ! -e "$STAMP" ] || [ -n "$(find "$STAMP" -mtime +0 2>/dev/null)" ] || ! have_lists; then
        updated_now=1
        do_update && touch "$STAMP"
      fi
    }
    cmd=; names=; exists=; verbose=
    while [ $# -gt 0 ]; do
      case "$1" in
        --wait|-X|--repository|--virtual|-t|--repositories-file) shift ;;
        -e|--installed) exists=1 ;;
        -v|-vv|--verbose) verbose=1 ;;
        -*) ;;
        *) if [ -z "$cmd" ]; then cmd=$1; else names="$names $1"; fi ;;
      esac
      [ $# -gt 0 ] && shift
    done
    mapped() { for n in $names; do m=$(map "$(base "$n")"); [ "$m" = - ] || printf '%s ' "$m"; done; }
    case "$cmd" in
      add)
        want=
        for p in $(mapped); do installed "$p" || want="$want $p"; done
        [ -n "$want" ] || exit 0
        refreshed=1
        refresh || refreshed=
        $APT install --no-install-recommends $want && exit 0
        # Lists from earlier today may name versions the mirrors have replaced: update and try once more.
        if [ -z "$updated_now" ] && do_update; then
          touch "$STAMP"
          $APT install --no-install-recommends $want && exit 0
        fi
        # Without package lists every name would look missing, and the app would never ask for it again.
        if [ -z "$refreshed" ] || ! have_lists; then
          echo "ERROR: apt update failed (temporary error): xem /etc/apt/sources.list và mạng của máy ảo" >&2
          exit 2
        fi
        # Report names that do not exist here the way apk does, so callers can skip them and retry.
        for n in $names; do
          b=$(base "$n"); m=$(map "$b")
          [ "$m" = - ] && continue
          for p in $m; do installable "$p" || { echo "  $b (no such package):" >&2; break; }; done
        done
        exit 1 ;;
      del) pkgs=$(mapped); [ -n "$pkgs" ] || exit 0; exec $APT remove $pkgs ;;
      info)
        if [ -n "$exists" ]; then
          rc=0
          for n in $names; do
            b=$(base "$n"); m=$(map "$b"); ok=1
            if [ "$m" != - ]; then for p in $m; do installed "$p" || ok=; done; fi
            if [ -n "$ok" ]; then echo "$b"; else rc=1; fi
          done
          exit $rc
        fi
        if [ -z "$names" ]; then
          if [ -n "$verbose" ]; then dpkg-query -W -f='${Package}-${Version}\n'; else dpkg-query -W -f='${Package}\n'; fi
          exit 0
        fi
        exec apt-cache show $(mapped) ;;
      update) do_update && touch "$STAMP" ;;
      upgrade) refresh; exec $APT upgrade ;;
      search) exec apt-cache search $names ;;
      list) exec dpkg -l $names ;;
      *) echo "apk: lệnh '$cmd' không có trên Debian/Ubuntu, hãy dùng apt." >&2; exit 1 ;;
    esac
    """#

    /// One-way copy of the system folders that cannot be live shares (iOS files carry no Linux ownership) into
    /// Cityiscoding/etc, opt, usr/local and var/log, so they can be read from Files. Secrets stay in the VM.
    static let systemMirror = #"""
    #!/bin/sh
    D=/documents
    mountpoint -q "$D" || exit 0
    mkdir -p /var/lib/3012
    STAMP=/var/lib/3012/mirror.stamp
    : > "$STAMP.new"
    for top in /etc /opt /usr/local /var/log; do
      [ -d "$top" ] || continue
      find "$top" \( -name node_modules -o -name __pycache__ -o -name .git -o -name 3012-ext -o -name 'cityiscoding-*' -o -name private \) -prune -o \
        -type f -size -1024k ! -name 'shadow*' ! -name 'gshadow*' ! -name '*_key' ! -name '*.key' ! -name '*.pem' ! -name 'authorized_keys*' -print 2>/dev/null |
      head -n 3000 | while IFS= read -r f; do
        copy="$D$f"
        # Only what changed since the last pass (or is missing).
        if [ -e "$copy" ] && [ -f "$STAMP" ] && [ ! "$f" -nt "$STAMP" ]; then continue; fi
        mkdir -p "${copy%/*}" 2>/dev/null && cp "$f" "$copy" 2>/dev/null
      done
    done
    if [ -d "$D/etc" ] && [ ! -e "$D/etc/_BAN-SAO-CHI-DOC.txt" ]; then
      echo 'Ban sao mot chieu tu may ao (etc, opt, usr/local, var/log): sua o day KHONG anh huong may ao. / One-way copy from the VM: edits here do not reach it.' > "$D/etc/_BAN-SAO-CHI-DOC.txt"
    fi
    mv "$STAMP.new" "$STAMP"
    """#

    /// `lightpanda`: the official Lightpanda headless browser for AI agents (AGPL-3.0, github.com/lightpanda-io/browser),
    /// downloaded on first use (pinned release and SHA-256), telemetry off. Its arm64 build needs glibc 2.38: used
    /// directly on Debian 13, otherwise inside a small Debian trixie rootfs.
    static let lightpanda = #"""
    #!/bin/sh
    # cityiscoding-lightpanda 1.0.6
    VER=1.0.6
    SHA=26e0042a52f493d8cc1b04faef42aea9b46bef9ccfcc86170098bd330c19a890
    DIR=/opt/cityiscoding-lightpanda
    BIN="$DIR/lightpanda-$VER"
    export LIGHTPANDA_DISABLE_TELEMETRY=true
    note() { echo "Cityiscoding: $*" >&2; }
    [ "$(uname -m)" = aarch64 ] || { note "Lightpanda: chỉ có bản arm64 cho máy ảo này"; exit 4; }
    command -v curl >/dev/null 2>&1 || apk --wait 300 add --no-cache curl >&2 || apt-get install -y curl >&2
    if [ ! -x "$BIN" ]; then
      note "tải Lightpanda $VER (~70 MB, một lần)…"
      mkdir -p "$DIR"
      curl -fL --retry 3 -s -o "$BIN.part" "https://github.com/lightpanda-io/browser/releases/download/$VER/lightpanda-aarch64-linux" ||
        { note "không tải được Lightpanda"; rm -f "$BIN.part"; exit 8; }
      echo "$SHA  $BIN.part" | sha256sum -c - >/dev/null 2>&1 || { note "sai SHA256, huỷ"; rm -f "$BIN.part"; exit 8; }
      chmod 755 "$BIN.part" && mv "$BIN.part" "$BIN"
      find "$DIR" -type f -name 'lightpanda-*' ! -name "lightpanda-$VER" -delete
    fi
    glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')
    if [ -n "$glibc" ] && [ "$(printf '%s\n2.38\n' "$glibc" | sort -V | head -n 1)" = 2.38 ]; then
      exec "$BIN" "$@"
    fi
    R=/opt/cityiscoding-trixie
    if [ ! -x "$R/bin/sh" ]; then
      note "cài Debian trixie tối giản (~30 MB, một lần) để chạy bản glibc…"
      T=$(mktemp -d)
      RB=https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/dist-arm64v8/trixie/slim/oci/blobs
      curl -fsL --retry 3 -o "$T/manifest.json" "$RB/image-manifest.json" || { note "không tải được manifest Debian"; rm -rf "$T"; exit 8; }
      DIG=$(tr -d '\n' < "$T/manifest.json" | sed 's/.*"layers":\[//' | grep -o 'sha256:[0-9a-f]\{64\}' | head -n 1 | cut -d: -f2)
      curl -fsL --retry 3 -o "$T/rootfs.tar.gz" "$RB/rootfs.tar.gz" || { note "không tải được rootfs Debian"; rm -rf "$T"; exit 8; }
      echo "$DIG  $T/rootfs.tar.gz" | sha256sum -c - >/dev/null 2>&1 || { note "sai SHA256 rootfs Debian"; rm -rf "$T"; exit 8; }
      rm -rf "$R.part"; mkdir -p "$R.part"
      tar -xzf "$T/rootfs.tar.gz" -C "$R.part" 2>/dev/null || { note "giải nén thất bại"; rm -rf "$R.part" "$T"; exit 8; }
      rm -rf "$R" "$T"; mv "$R.part" "$R"
    fi
    mountpoint -q "$R/proc" 2>/dev/null || { mkdir -p "$R/proc"; mount -t proc proc "$R/proc" 2>/dev/null; }
    for p in /sys /dev /tmp /root "$DIR"; do
      [ -e "$p" ] || continue
      mkdir -p "$R$p"
      mountpoint -q "$R$p" 2>/dev/null || mount --bind "$p" "$R$p" 2>/dev/null
    done
    cp -f /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null
    cp -f /etc/hosts "$R/etc/hosts" 2>/dev/null
    [ -s /etc/ssl/certs/ca-certificates.crt ] || apk --wait 120 add --no-cache ca-certificates >&2 2>/dev/null
    mkdir -p "$R/etc/ssl/certs"
    cp -f /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt" 2>/dev/null
    WD=$(pwd)
    exec chroot "$R" /bin/sh -c 'cd "$1" 2>/dev/null || cd /tmp; shift; exec "$@"' sh "$WD" "$BIN" "$@"
    """#

    /// Debian / Ubuntu apt and dpkg settings for an emulated CPU. Shared by the boot hooks and the first boot of a
    /// cloud image, so the first `apt update` already uses the trimmed sources (it used to download every
    /// component once, then the hooks trimmed them and forced a second full update).
    /// Every package with a systemd unit runs `systemctl daemon-reload` from its postinst: ~2.1 s each on an
    /// emulated CPU, 12 of them (~30 s) in the DietPi install measured on the iPhone (2026-12-09), and Debian /
    /// Ubuntu cloud installs the same way. Between `reloadBatchBegin` and `reloadBatchEnd` a shim makes those
    /// postinst reloads no-ops and one reload follows. It only acts for dpkg maintainer scripts
    /// (`DPKG_MAINTSCRIPT_NAME`) while the flag in /run exists, so a shim left by an interrupted run never hides
    /// a reload asked by the user, and does nothing after the next boot.
    static let reloadBatchBegin = #"""
    if [ -x /usr/bin/systemctl ] && [ -d /run/systemd/system ]; then
      # Dropbear's root PATH has no /usr/local/sbin: put it first so the maintainer scripts find the shim.
      export PATH="/usr/local/sbin:$PATH"
      : > /run/cityiscoding-noreload
      printf '%s\n' '#!/bin/sh' \
        'if [ -n "$DPKG_MAINTSCRIPT_NAME" ] && [ -e /run/cityiscoding-noreload ]; then for a; do [ "$a" = daemon-reload ] && exit 0; done; fi' \
        'exec /usr/bin/systemctl "$@"' > /usr/local/sbin/systemctl
      chmod 755 /usr/local/sbin/systemctl
    fi
    """#

    static let reloadBatchEnd = #"""
    if [ -e /run/cityiscoding-noreload ]; then
      rm -f /usr/local/sbin/systemctl /run/cityiscoding-noreload
      /usr/bin/systemctl daemon-reload
    fi
    """#

    static let aptTuning = #"""
    # Debian / Ubuntu installs on an emulated CPU: no fsync per unpacked file, no translations or documentation
    # (copyright files stay), no index diffs.
    if command -v dpkg >/dev/null 2>&1 && [ -d /etc/apt/apt.conf.d ]; then
      mkdir -p /etc/dpkg/dpkg.cfg.d
      printf '%s\n' force-unsafe-io 'path-exclude=/usr/share/doc/*' 'path-include=/usr/share/doc/*/copyright' \
        'path-exclude=/usr/share/man/*' 'path-exclude=/usr/share/locale/*' 'path-include=/usr/share/locale/locale.alias' \
        > /etc/dpkg/dpkg.cfg.d/90-cityiscoding
      printf '%s\n' 'Acquire::Languages "none";' 'Acquire::PDiffs "false";' 'Acquire::Retries "3";' \
        > /etc/apt/apt.conf.d/90-cityiscoding
      # man-db rebuilt its index after every install (minutes when emulated); manuals are not installed anyway.
      rm -f /var/lib/man-db/auto-update
      # Only main + universe of the release, -updates and -security: restricted, multiverse and backports made every
      # `apt update` download and parse lists nothing here installs from (once; the next update refreshes them).
      if [ ! -e /var/lib/3012/apt-sources-v1 ]; then
        for f in /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list.d/debian.sources; do
          [ -f "$f" ] || continue
          sed -i -E '/^Suites:/ s/ [a-z0-9]+-backports//g' "$f"
          case "$f" in *ubuntu.sources) sed -i -E 's/^Components:.*/Components: main universe/' "$f" ;; esac
        done
        rm -f /var/lib/apt/3012-updated; mkdir -p /var/lib/3012; touch /var/lib/3012/apt-sources-v1
      fi
    fi
    """#

    private static let hooksSystem = #"""
    \#(aptTuning)
    # Faster boots, once per system: every second of a boot is emulated.
    if [ ! -e /var/lib/3012/boot-tuned-v1 ]; then
      (
        if command -v systemctl >/dev/null 2>&1; then
          # Nothing here waits for "network online" (up to 2 min), snaps, the timers below or, after the first boot,
          # cloud-init (Python, every boot).
          systemctl mask systemd-networkd-wait-online.service NetworkManager-wait-online.service
          systemctl disable snapd.service snapd.socket snapd.seeded.service snapd.apparmor.service \
            motd-news.timer man-db.timer e2scrub_all.timer fstrim.timer apt-daily.timer apt-daily-upgrade.timer
          systemctl stop --no-block snapd.service snapd.socket snapd.seeded.service snapd.apparmor.service \
            motd-news.timer man-db.timer e2scrub_all.timer fstrim.timer apt-daily.timer apt-daily-upgrade.timer
          [ -d /etc/cloud ] && touch /etc/cloud/cloud-init.disabled
          # No boot menu wait, and far fewer lines on the emulated serial console.
          if command -v update-grub >/dev/null 2>&1; then
            mkdir -p /etc/default/grub.d
            printf '%s\n' 'GRUB_TIMEOUT=0' 'GRUB_TIMEOUT_STYLE=hidden' 'GRUB_RECORDFAIL_TIMEOUT=0' \
              'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT quiet systemd.show_status=auto"' \
              > /etc/default/grub.d/99-cityiscoding.cfg
            update-grub
          fi
        elif [ -f /etc/default/grub ] && command -v grub-mkconfig >/dev/null 2>&1; then
          sed -i -E 's/^#?GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' /etc/default/grub && grub-mkconfig -o /boot/grub/grub.cfg
        fi
        mkdir -p /var/lib/3012 && touch /var/lib/3012/boot-tuned-v1
      ) </dev/null >/var/log/3012-boot-tune.log 2>&1 &
    fi
    # Base tools terminal tabs rely on (one background transaction).
    need=
    for t in tmux sudo; do command -v "$t" >/dev/null 2>&1 || need="$need $t"; done
    if [ -n "$need" ]; then
      if command -v xbps-install >/dev/null 2>&1; then
        ( xbps-install -Sy $need </dev/null >/var/log/3012-base.log 2>&1 & )
      else
        ( apk --wait 600 add --no-cache $need </dev/null >/var/log/3012-base.log 2>&1 & )
      fi
    fi
    # Near real-time disk: dirty pages leave the guest after ~1 s (default 30 s) and ext4 commits every second, so a
    # killed app loses at most the last moment of writes. Data then sits in the disk image on the iPhone.
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/3012.conf <<'A3012_SYSCTL'
    vm.dirty_expire_centisecs = 100
    vm.dirty_writeback_centisecs = 100
    A3012_SYSCTL
    sysctl -q -p /etc/sysctl.d/3012.conf >/dev/null 2>&1
    mount -o remount,commit=1 / 2>/dev/null
    if ! grep -q 'commit=1' /etc/fstab 2>/dev/null; then
      sed -i -E '/[[:space:]]\/[[:space:]]+ext4[[:space:]]/ s/(ext4[[:space:]]+)([^[:space:]]+)/\1\2,commit=1/' /etc/fstab 2>/dev/null
    fi
    # A small /tmp in RAM runs out while compiling native modules.
    if awk '$2=="/tmp" && $3=="tmpfs" {f=1} END {exit !f}' /proc/mounts; then mount -o remount,size=2G /tmp 2>/dev/null; fi
    # Swap: npm and compilers were killed when RAM ran out (these VMs are installed without swap).
    if [ "$(awk 'NR>1' /proc/swaps 2>/dev/null | wc -l)" -eq 0 ] && [ "$(df -Pk /var | awk 'NR==2 {print $4}')" -gt 3000000 ]; then
      (
        if [ ! -f /var/swapfile ]; then
          fallocate -l 1G /var/swapfile 2>/dev/null || dd if=/dev/zero of=/var/swapfile bs=1M count=1024 2>/dev/null
          chmod 600 /var/swapfile && mkswap /var/swapfile >/dev/null
        fi
        swapon /var/swapfile && ! grep -q '^/var/swapfile' /etc/fstab && echo '/var/swapfile none swap sw 0 0' >> /etc/fstab
        command -v rc-update >/dev/null 2>&1 && rc-update add swap boot
      ) </dev/null >/dev/null 2>&1 &
    fi
    ( /usr/local/sbin/cityiscoding-node-setup </dev/null >/dev/null 2>&1 & )
    if ! grep -rqs 'A3012_' /etc/ssh/sshd_config /etc/ssh/sshd_config.d; then
      printf 'AcceptEnv LANG LC_* A3012_*\n' >> /etc/ssh/sshd_config
      reload_sshd
    fi
    # The app sends terminals, agents and status checks over one connection: sshd's default of 10 sessions per
    # connection refused some of them ("NIOSSHError").
    if ! grep -q '^MaxSessions 64' /etc/ssh/sshd_config; then
      sed -i -E '/^(MaxSessions|MaxStartups)[[:space:]]/d' /etc/ssh/sshd_config
      sed -i '1i MaxSessions 64' /etc/ssh/sshd_config
      sed -i '1i MaxStartups 30:30:100' /etc/ssh/sshd_config
      reload_sshd
    fi
    # System folders → iPhone, one way, every 10 minutes at the lowest priority.
    if [ ! -f /run/3012-mirror.pid ] || ! kill -0 "$(cat /run/3012-mirror.pid 2>/dev/null)" 2>/dev/null; then
      nohup sh -c 'sleep 60; while :; do nice -n 19 /usr/local/sbin/cityiscoding-mirror; sleep 600; done' </dev/null >/dev/null 2>&1 &
      echo $! > /run/3012-mirror.pid
    fi
    # The next boot with these same hooks takes the fast path.
    mkdir -p /var/lib/3012 && echo "${A3012_HOOKS_ID:-}" > /var/lib/3012/hooks.id
    echo hooks-ok
    """#

    /// Runs early on a cloud image until done once. An emulated CPU makes udev so slow that systemd gives up on the
    /// EFI partition after 90 s and drops into emergency mode (no SSH, no cloud-init): wait much longer from now on,
    /// never block on /boot/efi, and resume the normal boot if it already gave up.
    public static let cloudEarlyBoot = #"""
    if [ ! -e /var/lib/cityiscoding-early ]; then
      mkdir -p /etc/systemd/system.conf.d /var/lib
      printf '[Manager]\nDefaultDeviceTimeoutSec=900s\nDefaultTimeoutStartSec=900s\n' > /etc/systemd/system.conf.d/10-cityiscoding.conf
      sed -i -E '/[[:space:]]\/boot\/efi[[:space:]]/ s/(vfat[[:space:]]+)([^[:space:]]+)/\1\2,nofail,x-systemd.device-timeout=900s/' /etc/fstab
      echo 'Cityiscoding: [0/4] máy ảo chậm: chờ thiết bị lâu hơn / slow VM: longer device timeouts' > /dev/ttyAMA0 2>/dev/null
      systemctl daemon-reload
      if ! mountpoint -q /boot/efi || systemctl --quiet is-active emergency.target; then
        systemctl reset-failed
        # Leaving emergency mode drops cloud-init's later stages from the queue: put them back.
        systemctl --no-block start local-fs.target multi-user.target cloud-config.service cloud-final.service
      fi
      touch /var/lib/cityiscoding-early
    fi
    """#

    // MARK: - Debian netboot (mini.iso)

    /// Printed on the serial console by the preseed's last step; the system is on the disk then.
    public static let netinstDoneMarker = "3012-NETINST-DONE"

    /// Typed at the GRUB command line of the netboot ISO (menu: key `c`). `server` serves the two files below.
    public static func netinstGrubCommands(server: String) -> [String] {
        ["linux /linux auto=true priority=critical preseed/url=\(server)/preseed.cfg console=ttyAMA0 ---",
         "initrd /initrd.gz",
         "boot"]
    }

    /// Answers for debian-installer: whole disk, no desktop, only the tools the app needs. The installer refuses a
    /// system with a locked root and no user (it stops to ask), so it gets a throwaway random password that the late
    /// script locks before the system ever starts.
    public static func netinstPreseed(server: String, rootPassword: String) -> String {
        """
        d-i debian-installer/locale string en_US.UTF-8
        d-i keyboard-configuration/xkb-keymap select us
        d-i netcfg/choose_interface select auto
        d-i netcfg/get_hostname string cityiscoding-vm
        d-i netcfg/get_domain string
        d-i netcfg/hostname string cityiscoding-vm
        d-i mirror/country string manual
        d-i mirror/http/hostname string deb.debian.org
        d-i mirror/http/directory string /debian
        d-i mirror/http/proxy string
        d-i passwd/root-login boolean true
        d-i passwd/make-user boolean false
        d-i passwd/root-password password \(rootPassword)
        d-i passwd/root-password-again password \(rootPassword)
        d-i clock-setup/utc boolean true
        d-i time/zone string UTC
        d-i clock-setup/ntp boolean false
        d-i partman-auto/disk string /dev/vda
        d-i partman-auto/method string regular
        d-i partman-partitioning/choose_label select gpt
        d-i partman-partitioning/default_label string gpt
        d-i partman-auto/expert_recipe string cityiscoding :: 538 538 538 free $iflabel{ gpt } $reusemethod{ } method{ efi } format{ } . 2000 10000 -1 ext4 method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ / } .
        d-i partman-auto/choose_recipe select cityiscoding
        d-i partman-basicfilesystems/no_swap boolean false
        d-i partman-partitioning/confirm_write_new_label boolean true
        d-i partman/choose_partition select finish
        d-i partman/confirm boolean true
        d-i partman/confirm_nooverwrite boolean true
        d-i base-installer/install-recommends boolean false
        d-i apt-setup/cdrom/set-first boolean false
        d-i apt-setup/enable-source-repositories boolean false
        tasksel tasksel/first multiselect
        d-i pkgsel/include string openssh-server sudo git curl ca-certificates tmux socat rsync procps psmisc nano less unzip
        d-i pkgsel/upgrade select none
        popularity-contest popularity-contest/participate boolean false
        d-i grub-installer/only_debian boolean true
        d-i grub-installer/force-efi-extra-removable boolean true
        d-i grub-installer/bootdev string /dev/vda
        d-i debian-installer/add-kernel-opts string console=ttyAMA0
        d-i finish-install/reboot_in_progress note
        d-i preseed/late_command string wget -O /target/tmp/cityiscoding-late.sh \(server)/late.sh && in-target sh /tmp/cityiscoding-late.sh && echo \(netinstDoneMarker) > /dev/ttyAMA0

        """
    }

    /// Kernel and initrd of the Debian netinst CD (text installer), checked in debian-13.8.0-arm64-netinst.iso's
    /// boot/grub/grub.cfg (2026-12-07); the mini.iso's /linux and /initrd.gz are the fallback.
    public static let netinstCDKernels = [("/install.a64/vmlinuz", "/install.a64/initrd.gz"), ("/linux", "/initrd.gz")]

    /// The desktop user: no password (the screen and sudo never ask), auto-login to Xfce.
    public static let desktopUser = "cityiscoding"

    /// The desktop VMs' clock: the user's own time zone (the emulated RTC stays UTC).
    public static let desktopTimeZone = "Asia/Ho_Chi_Minh"

    /// Shared by the Alpine (chroot) and Debian (in-target) desktop installs, run as root after the user exists:
    /// Vietnam time, Vietnamese session language, fcitx5 + Unikey (Ctrl+Space switches between English and Vietnamese),
    /// and a second way to mount the iPhone shares: at login (sudo), in case the boot hook did not run or failed.
    /// The light browser (Falkon) is in each distribution's package list.
    public static let desktopRegional = #"""
    # Việt Nam: giờ, ngôn ngữ, bộ gõ / time zone, language, input method
    TZ3012=\#(desktopTimeZone)
    if [ -e "/usr/share/zoneinfo/$TZ3012" ]; then
      ln -sf "/usr/share/zoneinfo/$TZ3012" /etc/localtime; echo "$TZ3012" > /etc/timezone
    fi
    if [ -f /etc/locale.gen ]; then
      sed -i -E 's/^# *(vi_VN\.UTF-8 UTF-8)/\1/; s/^# *(en_US\.UTF-8 UTF-8)/\1/' /etc/locale.gen
      locale-gen >/dev/null 2>&1
      update-locale LANG=vi_VN.UTF-8 >/dev/null 2>&1
    fi
    mkdir -p /etc/profile.d /etc/xdg/autostart
    printf 'export LANG=vi_VN.UTF-8\nexport GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx SDL_IM_MODULE=fcitx\n' \
      > /etc/profile.d/cityiscoding-vi.sh
    for v in GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx; do
      grep -qx "$v" /etc/environment 2>/dev/null || echo "$v" >> /etc/environment
    done
    [ -e /etc/xdg/autostart/org.fcitx.Fcitx5.desktop ] ||
      printf '[Desktop Entry]\nType=Application\nName=Fcitx 5\nExec=fcitx5 -d\nNoDisplay=true\n' > /etc/xdg/autostart/cityiscoding-fcitx5.desktop
    for h in /etc/skel /home/*; do
      [ -d "$h" ] || continue
      mkdir -p "$h/.config/fcitx5"
      [ -f "$h/.config/fcitx5/profile" ] ||
        printf '[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=keyboard-us\n\n[Groups/0/Items/0]\nName=keyboard-us\nLayout=\n\n[Groups/0/Items/1]\nName=unikey\nLayout=\n\n[GroupOrder]\n0=Default\n' \
          > "$h/.config/fcitx5/profile"
      [ "$h" = /etc/skel ] || chown -R "$(stat -c %u:%g "$h")" "$h/.config"
    done
    mkdir -p /usr/local/bin
    printf '#!/bin/sh\nmountpoint -q /mnt/3012/root 2>/dev/null && exit 0\nsudo -n /bin/sh /usr/local/sbin/cityiscoding-desktop-shares --boot >>/tmp/cityiscoding-shares.log 2>&1\n' \
      > /usr/local/bin/cityiscoding-shares-login
    chmod 755 /usr/local/bin/cityiscoding-shares-login
    printf '[Desktop Entry]\nType=Application\nName=Cityiscoding shares\nExec=/usr/local/bin/cityiscoding-shares-login\nNoDisplay=true\n' \
      > /etc/xdg/autostart/cityiscoding-shares.desktop
    """#

    /// The GRUB commands for a desktop VM: same unattended installer, kernel console on the screen and the serial port
    /// (the app follows the install there), the desktop's preseed.
    public static func netinstDesktopGrubCommands(server: String, kernel: String, initrd: String) -> [String] {
        ["linux \(kernel) auto=true priority=critical preseed/url=\(server)/preseed.cfg console=tty1 console=ttyAMA0 ---",
         "initrd \(initrd)",
         "boot"]
    }

    /// The terminal preseed, changed for a light graphical system: a sudo user instead of root, Xorg + LightDM + the
    /// core of Xfce without recommends (GNOME / task-xfce-desktop pull in far more than an emulated CPU can carry),
    /// the netinst CD's own packages first, no question about more media.
    public static func netinstDesktopPreseed(server: String, userPassword: String) -> String {
        var text = netinstPreseed(server: server, rootPassword: userPassword)
            .replacingOccurrences(of: "d-i apt-setup/cdrom/set-first boolean false\n", with: "")
        let root = ["d-i passwd/root-login boolean true", "d-i passwd/make-user boolean false",
                    "d-i passwd/root-password password \(userPassword)", "d-i passwd/root-password-again password \(userPassword)"]
        let user = ["d-i passwd/root-login boolean false", "d-i passwd/make-user boolean true",
                    "d-i passwd/user-fullname string Cityiscoding", "d-i passwd/username string \(desktopUser)",
                    "d-i passwd/user-password password \(userPassword)", "d-i passwd/user-password-again password \(userPassword)",
                    "d-i user-setup/allow-password-weak boolean true", "d-i user-setup/encrypt-home boolean false",
                    "d-i passwd/user-default-groups string audio cdrom video sudo plugdev netdev users"]
        text = text.replacingOccurrences(of: root.joined(separator: "\n"), with: user.joined(separator: "\n"))
        text = text.replacingOccurrences(
            of: "d-i pkgsel/include string openssh-server sudo git curl ca-certificates tmux socat rsync procps psmisc nano less unzip",
            with: "d-i pkgsel/include string sudo acpid dbus-x11 xorg lightdm lightdm-gtk-greeter xfce4 xfce4-terminal "
                + "fonts-dejavu-core git curl ca-certificates nano less unzip locales tzdata falkon "
                + "fcitx5 fcitx5-unikey fcitx5-frontend-gtk3 fcitx5-frontend-qt6")
        text = text.replacingOccurrences(of: "d-i time/zone string UTC", with: "d-i time/zone string \(desktopTimeZone)")
        text = text.replacingOccurrences(of: "d-i debian-installer/add-kernel-opts string console=ttyAMA0",
                                         with: "d-i debian-installer/add-kernel-opts string console=tty1 console=ttyAMA0")
        text = text.replacingOccurrences(
            of: "d-i preseed/late_command string wget -O /target/tmp/cityiscoding-late.sh \(server)/late.sh && ",
            with: "d-i preseed/late_command string wget -O /target/tmp/cityiscoding-late.sh \(server)/late.sh && "
                + "wget -O /target/usr/local/sbin/cityiscoding-desktop-shares \(server)/shares.sh && ")
        text += """
        d-i apt-setup/cdrom/set-first boolean true
        d-i apt-setup/cdrom/set-next boolean false
        d-i apt-setup/cdrom/set-failed boolean false
        d-i apt-setup/disable-cdrom-entries boolean true
        d-i hw-detect/load_firmware boolean false
        d-i localechooser/supported-locales multiselect en_US.UTF-8, vi_VN.UTF-8

        """
        return text
    }

    /// In-target, before the reboot: password-less user with sudo, LightDM auto-login to Xfce, no compositor (every
    /// frame is drawn by the emulated CPU and sent over VNC), the iPhone shares at every boot, ACPI power button.
    public static let netinstDesktopLateScript = #"""
    #!/bin/sh
    U=cityiscoding
    passwd -l root >/dev/null 2>&1
    passwd -d "$U" >/dev/null
    printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$U" > /etc/sudoers.d/cityiscoding
    chmod 440 /etc/sudoers.d/cityiscoding
    mkdir -p /etc/lightdm/lightdm.conf.d
    printf '[Seat:*]\nautologin-user=%s\nautologin-user-timeout=0\nautologin-session=xfce\nuser-session=xfce\n' "$U" \
      > /etc/lightdm/lightdm.conf.d/50-cityiscoding.conf
    groupadd -r autologin 2>/dev/null; usermod -aG autologin "$U" 2>/dev/null
    X=/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml
    [ -f "$X" ] && sed -i -E 's/(name="use_compositing" type="bool" value=)"true"/\1"false"/' "$X"
    chmod 755 /usr/local/sbin/cityiscoding-desktop-shares
    cat > /etc/systemd/system/cityiscoding-shares.service <<'EOF'
    [Unit]
    Description=Cityiscoding shared folders (iPhone)
    After=systemd-modules-load.service local-fs.target
    Before=display-manager.service

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /usr/local/sbin/cityiscoding-desktop-shares --boot

    [Install]
    WantedBy=multi-user.target
    EOF
    systemctl enable cityiscoding-shares.service acpid.service lightdm.service >/dev/null 2>&1
    \#(desktopRegional)
    systemctl set-default graphical.target >/dev/null 2>&1
    sed -i -E 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' /etc/default/grub
    update-grub >/dev/null 2>&1
    exit 0
    """#

    /// The terminal Alpine install (setup-alpine onto /dev/vda), then a light graphical system installed into it from
    /// the live ISO (chroot, apk): Xorg on eudev, LightDM auto-login to Xfce for a password-less sudo user, no
    /// compositor, ACPI power button, the iPhone shares at every boot. Prints the same "done" line as the terminal one.
    public static func alpineDesktopInstall(publicKey: String) -> String {
        var base = alpineInstall(publicKey: publicKey)
        while base.last?.isWhitespace == true { base.removeLast() }
        let tail = "sync\necho \"Cityiscoding: cài đặt xong\"\nexit 0"
        // Checked by Tools/tests; never a crash in the app: without the known ending, only the base system installs.
        guard base.hasSuffix(tail) else { return base }
        return String(base.dropLast(tail.count)) + alpineDesktopPart
            + "mkdir -p /tmp/r/usr/local/sbin\ncat > /tmp/r/usr/local/sbin/cityiscoding-desktop-shares <<'SHARES_3012'\n"
            + desktopShares + "SHARES_3012\nchmod 755 /tmp/r/usr/local/sbin/cityiscoding-desktop-shares\n"
            + alpineDesktopEnd
    }

    private static let alpineDesktopPart = #"""
    echo "Cityiscoding: [2/2] cài giao diện Xfce, tiếng Việt, Falkon (tải ~700 MB, lâu nhất) / installing the Xfce desktop…"
    mkdir -p /tmp/r && mount "$ROOTDEV" /tmp/r || exit 4
    for d in dev proc sys; do mount --bind /$d /tmp/r/$d; done
    cp /etc/resolv.conf /tmp/r/etc/resolv.conf 2>/dev/null
    cat > /tmp/r/tmp/3012-desktop.sh <<'DESKTOP_3012'
    set -u
    AV=$(cut -d. -f1,2 /etc/alpine-release)
    grep -q '^[^#].*/community' /etc/apk/repositories ||
      printf 'https://dl-cdn.alpinelinux.org/alpine/v%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/v%s/community\n' "$AV" "$AV" > /etc/apk/repositories
    apk update >/dev/null || exit 5
    apk add xorg-server xf86-input-libinput eudev mesa-dri-gallium dbus dbus-x11 elogind polkit-elogind \
      lightdm lightdm-gtk-greeter xfce4 xfce4-terminal font-dejavu sudo || exit 6
    # Vietnamese and the light browser: a missing extra must not cost the whole desktop.
    apk add tzdata musl-locales fcitx5 fcitx5-unikey fcitx5-gtk3 fcitx5-qt falkon xfce4-panel-lang xfce4-session-lang \
      xfce4-settings-lang xfdesktop-lang xfwm4-lang thunar-lang xfce4-terminal-lang lightdm-gtk-greeter-lang ||
      echo "Cityiscoding: CẢNH BÁO / WARNING: thiếu gói tiếng Việt hoặc trình duyệt / Vietnamese or browser packages missing"
    rc-update del mdev sysinit >/dev/null 2>&1
    for s in udev udev-trigger udev-settle; do rc-update add $s sysinit >/dev/null; done
    rc-update add udev-postmount default >/dev/null
    for s in dbus elogind lightdm acpid local; do rc-update add $s default >/dev/null 2>&1; done
    U=cityiscoding
    id "$U" >/dev/null 2>&1 || adduser -D -g Cityiscoding "$U"
    passwd -d "$U" >/dev/null
    for g in video input audio wheel netdev autologin; do addgroup -S "$g" 2>/dev/null; addgroup "$U" "$g" 2>/dev/null; done
    mkdir -p /etc/sudoers.d && printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$U" > /etc/sudoers.d/cityiscoding && chmod 440 /etc/sudoers.d/cityiscoding
    mkdir -p /etc/lightdm/lightdm.conf.d
    printf '[Seat:*]\nautologin-user=%s\nautologin-user-timeout=0\nautologin-session=xfce\nuser-session=xfce\n' "$U" \
      > /etc/lightdm/lightdm.conf.d/50-cityiscoding.conf
    X=/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml
    [ -f "$X" ] && sed -i -E 's/(name="use_compositing" type="bool" value=)"true"/\1"false"/' "$X"
    mkdir -p /etc/local.d
    printf '#!/bin/sh\n/bin/sh /usr/local/sbin/cityiscoding-desktop-shares --boot >/var/log/cityiscoding-shares.log 2>&1\n' > /etc/local.d/cityiscoding-shares.start
    chmod 755 /etc/local.d/cityiscoding-shares.start
    \#(desktopRegional)
    exit 0
    DESKTOP_3012

    """# + "\n"

    private static let alpineDesktopEnd = #"""
    chroot /tmp/r /bin/sh /tmp/3012-desktop.sh; RC=$?
    rm -f /tmp/r/tmp/3012-desktop.sh
    for d in sys proc dev; do umount /tmp/r/$d 2>/dev/null; done
    umount /tmp/r
    [ "$RC" -eq 0 ] || { echo "Cityiscoding: LỖI / ERROR: cài giao diện thất bại ($RC)"; exit "$RC"; }
    sync
    echo "Cityiscoding: cài đặt xong"
    exit 0

    """#

    /// Runs inside the freshly installed system (in-target) before the installer reboots.
    public static func netinstLateScript(publicKey: String) -> String {
        let key = publicKey.replacingOccurrences(of: "'", with: "")
        return "#!/bin/sh\nKEY='" + key + "'\n" + #"""
        set -e
        # The installer's throwaway password: key login only from now on.
        passwd -l root >/dev/null
        mkdir -p /root/.ssh /etc/ssh/authorized_keys /etc/ssh/sshd_config.d /documents /opt/3012-ext /etc/modules-load.d
        chmod 700 /root/.ssh
        printf '%s\n' "$KEY" > /root/.ssh/authorized_keys
        chmod 600 /root/.ssh/authorized_keys
        printf '%s\n' "$KEY" > /etc/ssh/authorized_keys/root
        chmod 755 /etc/ssh/authorized_keys
        chmod 644 /etc/ssh/authorized_keys/root
        cat > /etc/ssh/sshd_config.d/00-cityiscoding.conf <<'EOF'
        PermitRootLogin prohibit-password
        PasswordAuthentication no
        UseDNS no
        MaxSessions 64
        MaxStartups 30:30:100
        AcceptEnv LANG LC_* A3012_*
        AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u
        EOF
        printf '9p\n9pnet_virtio\n' > /etc/modules-load.d/3012.conf
        for pair in documents:/documents ext3012:/opt/3012-ext; do
          tag=${pair%%:*}; dir=${pair#*:}
          grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail,x-systemd.requires=systemd-modules-load.service 0 0" >> /etc/fstab
        done
        # No wait at the boot menu: every start costs those seconds on an emulated CPU.
        sed -i -E 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' /etc/default/grub
        update-grub >/dev/null 2>&1 || true
        systemctl enable ssh serial-getty@ttyAMA0.service >/dev/null 2>&1 || true
        """# + "\n"
    }

    /// First boot of the DietPi VM image, run over the image's own SSH server (Dropbear, default login): there is no
    /// cloud-init and its serial console is masked. Installs the app's key and OpenSSH, turns off DietPi's
    /// interactive first-run setup, locks the default passwords and hands port 22 over to OpenSSH.
    public static func dietpiFirstBoot(publicKey: String) -> String {
        let key = publicKey.replacingOccurrences(of: "'", with: "")
        return "KEY='" + key + "'\n" + dietpiFirstBootHead + "\n"
            + GuestToolScripts.install(GuestToolScripts.aptHeal, at: "/usr/local/sbin/cityiscoding-apt-heal", tag: "A3012_APT_HEAL")
            + dietpiFirstBootTail
    }

    private static let dietpiFirstBootHead = #"""
    export DEBIAN_FRONTEND=noninteractive
    say() { echo "Cityiscoding: $*"; echo "Cityiscoding: $*" > /dev/ttyAMA0 2>/dev/null; }
    say "[1/4] SSH key…"
    mkdir -p /root/.ssh /etc/ssh/authorized_keys /etc/ssh/sshd_config.d
    chmod 700 /root/.ssh
    grep -qxF "$KEY" /root/.ssh/authorized_keys 2>/dev/null || printf '%s\n' "$KEY" >> /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    cp /root/.ssh/authorized_keys /etc/ssh/authorized_keys/root
    chmod 755 /etc/ssh/authorized_keys
    chmod 644 /etc/ssh/authorized_keys/root
    say "[2/4] tắt trình cài tương tác của DietPi / turning off DietPi's interactive setup…"
    # Stage 2 = "first-run setup done": a login no longer starts dietpi-update and the software menu.
    echo 2 > /boot/dietpi/.install_stage
    sed -i -E 's/^CONFIG_CHECK_DIETPI_UPDATES=.*/CONFIG_CHECK_DIETPI_UPDATES=0/; s/^CONFIG_CHECK_APT_UPDATES=.*/CONFIG_CHECK_APT_UPDATES=0/; s/^CONFIG_SERIAL_CONSOLE_ENABLE=.*/CONFIG_SERIAL_CONSOLE_ENABLE=1/; s/^SURVEY_OPTED_IN=.*/SURVEY_OPTED_IN=0/' /boot/dietpi.txt
    systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
    say "[3/4] OpenSSH, git, sudo… (tải từ mạng / needs network)"
    # DietPi recompresses every package list to xz and keeps no apt cache: on an emulated CPU the first
    # `apt update` alone then took more than a quarter of an hour.
    printf '%s\n' '#clear Acquire::IndexTargets::deb::Packages::KeepCompressedAs;' \
      '#clear Acquire::IndexTargets::deb::Translations::KeepCompressedAs;' 'Acquire::GzipIndexes "false";' \
      'Dir::Cache::pkgcache "pkgcache.bin";' > /etc/apt/apt.conf.d/99cityiscoding
    # No service may start while installing: port 22 still belongs to the server this script runs on.
    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
    chmod 755 /usr/sbin/policy-rc.d
    \#(reloadBatchBegin)
    """#

    private static let dietpiFirstBootTail = #"""
    cat > /etc/ssh/sshd_config.d/00-cityiscoding.conf <<'EOF'
    PermitRootLogin prohibit-password
    PasswordAuthentication no
    UseDNS no
    MaxSessions 64
    MaxStartups 30:30:100
    AcceptEnv LANG LC_* A3012_*
    AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u
    EOF
    /usr/local/sbin/cityiscoding-apt-heal || say "apt update lỗi / apt update failed"
    apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends openssh-server sudo git curl ca-certificates tmux socat rsync procps psmisc nano less unzip
    RC=$?
    rm -f /usr/sbin/policy-rc.d
    \#(reloadBatchEnd)
    [ "$RC" -eq 0 ] || { say "apt lỗi / apt failed ($RC)"; exit "$RC"; }
    grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    ssh-keygen -A >/dev/null 2>&1
    mkdir -p /run/sshd
    "$(command -v sshd || echo /usr/sbin/sshd)" -t || { say "cấu hình sshd lỗi / bad sshd configuration"; exit 20; }
    mkdir -p /documents /opt/3012-ext /etc/modules-load.d
    printf '9p\n9pnet_virtio\n' > /etc/modules-load.d/3012.conf
    for pair in documents:/documents ext3012:/opt/3012-ext; do
      tag=${pair%%:*}; dir=${pair#*:}
      grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail,x-systemd.requires=systemd-modules-load.service 0 0" >> /etc/fstab
    done
    # The app's console view: DietPi masks the serial login.
    systemctl unmask serial-getty@ttyAMA0.service >/dev/null 2>&1
    systemctl enable --now serial-getty@ttyAMA0.service >/dev/null 2>&1
    say "[4/4] chuyển sang OpenSSH / switching to OpenSSH…"
    # The published default passwords of the image must not stay.
    passwd -l root >/dev/null
    id dietpi >/dev/null 2>&1 && passwd -l dietpi >/dev/null
    systemctl unmask ssh.service >/dev/null 2>&1
    systemctl enable ssh.service >/dev/null 2>&1
    sync
    # Detached: stopping Dropbear must not cut off the rest of this command.
    systemd-run --quiet --no-block sh -c 'sleep 3; systemctl disable --now dropbear.service; systemctl reset-failed ssh.service; systemctl restart ssh.service'
    say "3012-CLOUD-READY"
    """#

    /// First boot of a Debian / Ubuntu cloud image (run by cloud-init as root).
    public static let cloudFirstBoot = cloudFirstBootHead + "\n"
        + GuestToolScripts.install(GuestToolScripts.aptHeal, at: "/usr/local/sbin/cityiscoding-apt-heal", tag: "A3012_APT_HEAL")
        + cloudFirstBootTail

    private static let cloudFirstBootHead = #"""
    #!/bin/sh
    # cityiscoding first boot
    say() { echo "Cityiscoding: $*" > /dev/ttyAMA0 2>/dev/null; echo "Cityiscoding: $*"; }
    # cloud-init runcmd runs once even when it fails. Keep a disk-backed retry for the next boot.
    cat > /etc/systemd/system/cityiscoding-firstboot-retry.service <<'EOF'
    [Unit]
    Description=Retry Cityiscoding first boot
    After=network-online.target cloud-final.service
    Wants=network-online.target
    ConditionPathExists=!/etc/cloud/cloud-init.disabled
    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/cityiscoding-firstboot
    StandardOutput=journal+console
    StandardError=journal+console
    [Install]
    WantedBy=multi-user.target
    EOF
    systemctl daemon-reload
    systemctl enable cityiscoding-firstboot-retry.service || { say "3012-CLOUD-FAILED: cannot enable retry"; exit 1; }
    export DEBIAN_FRONTEND=noninteractive
    say "[1/4] SSH…"
    mkdir -p /etc/ssh/sshd_config.d /etc/ssh/authorized_keys
    cat > /etc/ssh/sshd_config.d/00-cityiscoding.conf <<'EOF'
    PermitRootLogin prohibit-password
    UseDNS no
    AcceptEnv LANG LC_* A3012_*
    AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u
    EOF
    grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    cp /root/.ssh/authorized_keys /etc/ssh/authorized_keys/root && chmod 644 /etc/ssh/authorized_keys/root
    systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null
    say "[2/4] tắt dịch vụ nền nặng / disabling heavy background services…"
    # One `mask` for all of them, then the running ones are told to stop without waiting: `mask --now` per unit
    # waited for every stop in turn (snapd alone takes minutes on an emulated CPU), 4-5 minutes in total.
    units="apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service
      man-db.timer e2scrub_all.timer motd-news.timer snapd.service snapd.socket snapd.seeded.service fwupd.service
      fwupd-refresh.timer multipathd.service multipathd.socket ModemManager.service udisks2.service apport.service
      apparmor.service systemd-networkd-wait-online.service e2scrub_reap.service"
    systemctl mask $units >/dev/null 2>&1
    systemctl stop --no-block $units >/dev/null 2>&1
    # Rebuilding the manual-page index after every apt install takes minutes on an emulated CPU.
    echo 'man-db man-db/auto-update boolean false' | debconf-set-selections 2>/dev/null
    rm -f /var/lib/man-db/auto-update
    say "[3/4] thư mục chia sẻ / shared folders…"
    mkdir -p /documents /opt/3012-ext /etc/modules-load.d
    printf '9p\n9pnet_virtio\n' > /etc/modules-load.d/3012.conf
    modprobe 9pnet_virtio 2>/dev/null; modprobe 9p 2>/dev/null
    for pair in documents:/documents ext3012:/opt/3012-ext; do
      tag=${pair%%:*}; dir=${pair#*:}
      grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail,x-systemd.requires=systemd-modules-load.service 0 0" >> /etc/fstab
    done
    \#(aptTuning)
    say "[4/4] sudo, git, tmux… (cần mạng / needs network)"
    """#

    private static let cloudFirstBootTail = #"""
    failed() {
      say "3012-CLOUD-FAILED: $*"
      exit 1
    }
    /usr/local/sbin/cityiscoding-apt-heal || failed "apt update failed; check network and repositories"
    \#(reloadBatchBegin)
    apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends sudo git curl ca-certificates tmux socat rsync procps psmisc nano less unzip
    RC=$?
    \#(reloadBatchEnd)
    [ "$RC" -eq 0 ] || failed "apt install failed; check package errors and network"
    command -v apt-get >/dev/null 2>&1 && command -v sudo >/dev/null 2>&1 && dpkg-query -W -f='${Status}' sudo | grep -q 'install ok installed' ||
      failed "native apt/sudo validation failed"
    touch /etc/cloud/cloud-init.disabled || failed "cannot disable cloud-init"
    systemctl disable cityiscoding-firstboot-retry.service >/dev/null 2>&1 || true
    sync
    echo "3012-CLOUD-READY" > /dev/ttyAMA0 2>/dev/null || echo "3012-CLOUD-READY" > /dev/console
    """#

    /// First boot of the Alpine cloud image (OpenRC, apk). Leaves the system like the one `setup-alpine` installs;
    /// the hooks run after each boot do the rest.
    public static let cloudFirstBootAlpine = #"""
    #!/bin/sh
    # cityiscoding first boot (Alpine)
    say() { echo "Cityiscoding: $*" > /dev/ttyAMA0 2>/dev/null; echo "Cityiscoding: $*"; }
    say "[1/4] SSH…"
    command -v sshd >/dev/null 2>&1 || apk add openssh
    # A locked root account ("!") is refused by sshd even with a key.
    sed -i 's/^root:!\*\{0,1\}:/root:*:/' /etc/shadow
    mkdir -p /etc/ssh/sshd_config.d /etc/ssh/authorized_keys
    cat > /etc/ssh/sshd_config.d/00-cityiscoding.conf <<'EOF'
    PermitRootLogin prohibit-password
    UseDNS no
    AcceptEnv LANG LC_* A3012_*
    AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u
    EOF
    grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    cp /root/.ssh/authorized_keys /etc/ssh/authorized_keys/root && chmod 644 /etc/ssh/authorized_keys/root
    rc-update add sshd default >/dev/null 2>&1
    ssh-keygen -A >/dev/null 2>&1
    rc-service sshd restart
    say "[2/4] …"
    grep -q '^ttyAMA0' /etc/inittab || echo 'ttyAMA0::respawn:/sbin/getty -L 0 ttyAMA0 vt100' >> /etc/inittab
    say "[3/4] thư mục chia sẻ / shared folders…"
    mkdir -p /documents /opt/3012-ext
    for m in 9pnet_virtio 9p; do grep -qx "$m" /etc/modules 2>/dev/null || echo "$m" >> /etc/modules; modprobe "$m" 2>/dev/null; done
    for pair in documents:/documents ext3012:/opt/3012-ext; do
      tag=${pair%%:*}; dir=${pair#*:}
      grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=mmap,nofail 0 0" >> /etc/fstab
    done
    rc-update add netmount default >/dev/null 2>&1
    mount -a 2>/dev/null
    say "[4/4] sudo, git, tmux… (cần mạng / needs network)"
    apk update && apk add sudo bash git curl ca-certificates tmux socat rsync procps nano less unzip ||
      say "apk lỗi, bộ công cụ sẽ được cài lại sau / apk failed, tools will be retried later"
    touch /etc/cloud/cloud-init.disabled
    sync
    echo "3012-CLOUD-READY" > /dev/ttyAMA0 2>/dev/null || echo "3012-CLOUD-READY" > /dev/console
    """#
}
