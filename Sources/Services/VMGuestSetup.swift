import Foundation

/// First-run installation of the terminal VM and the small hooks 3012 keeps inside the guest.
///
/// The installer boots the ISO, logs in on the serial console and runs Alpine's own `setup-alpine` with an answer
/// file: the system is installed on `disk.img` (`setup-disk -m sys`, no swap), never left running from RAM. It then
/// adds this device's SSH key, a serial getty, the virtio-9p shares and the `claude` wrapper, powers off and boots the
/// installed disk. Every step is visible in the live console, where the user can also type if Alpine asks something.
@MainActor
public final class VMGuestSetup: ObservableObject {
    public static let shared = VMGuestSetup()

    public enum Phase: Equatable {
        case idle
        case booting
        case loggingIn
        case installing
        case rebooting
        case waitingForSSH
        case done
        case needsRelaunch
        case failed(String)

        public var isWorking: Bool {
            switch self {
            case .booting, .loggingIn, .installing, .rebooting, .waitingForSSH: return true
            default: return false
            }
        }
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var step = ""

    private var listener: UUID?
    /// The last ~64 KB of console text, and how many UTF-8 bytes were dropped before it. Marks are absolute byte
    /// positions, so they stay valid after trimming (a long setup-alpine log used to make every later wait blind).
    private var transcript = ""
    private var dropped = 0
    private var task: Task<Void, Never>?

    private init() {}

    private var position: Int { dropped + transcript.utf8.count }

    // MARK: - Console "expect"

    private func startListening() {
        transcript = ""
        dropped = 0
        if let listener { VirtualMachineService.shared.removeConsoleListener(listener) }
        listener = VirtualMachineService.shared.addConsoleListener { [weak self] bytes in
            guard let self else { return }
            let text = ClaudeCodeSSHService.stripANSI(String(decoding: bytes, as: UTF8.self))
            self.transcript += text
            if self.transcript.utf8.count > 64 * 1024 {
                let kept = String(self.transcript.suffix(48 * 1024))
                self.dropped += self.transcript.utf8.count - kept.utf8.count
                self.transcript = kept
            }
        }
    }

    private func stopListening() {
        if let listener { VirtualMachineService.shared.removeConsoleListener(listener) }
        listener = nil
    }

    private func text(since mark: Int) -> String {
        let utf8 = transcript.utf8
        let local = max(0, mark - dropped)
        guard local < utf8.count else { return "" }
        return String(decoding: Array(utf8.dropFirst(local)), as: UTF8.self)
    }

    /// Waits until one of `needles` appears in the console output after `mark` (default: now).
    private func waitFor(_ needles: [String], timeout: TimeInterval, from mark: Int? = nil) async -> String? {
        let start = mark ?? position
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return nil }
            if !VirtualMachineService.shared.runState.isActive { return nil }
            let fresh = text(since: start)
            if let hit = needles.first(where: { fresh.contains($0) }) { return hit }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return nil
    }

    private func type(_ text: String) {
        VirtualMachineService.shared.sendToConsole(text)
    }

    /// Sends a file through the serial console as base64 (short lines, so the tty line limit is never reached).
    private func upload(_ content: String, to path: String) async -> Bool {
        let encoded = Data(content.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        type("cat > /tmp/3012.b64 <<'3012EOF'\n")
        for chunk in encoded.split(separator: "\n") {
            type(String(chunk) + "\n")
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        type("3012EOF\nbase64 -d /tmp/3012.b64 > \(path) && echo 3012-UP\"\"LOADED\n")
        return await waitFor(["3012-UPLOADED"], timeout: 90) != nil
    }

    // MARK: - Install

    public func cancel() {
        task?.cancel()
        task = nil
        stopListening()
        phase = .idle
        Task { await VirtualMachineService.shared.stop(force: true) }
    }

    /// Installs the system of `vm` (which has the ISO attached) onto its disk, then boots the disk.
    public func install(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking else { return }
        task = Task { await self.run(vm) }
    }

    /// Boots an already installed VM from its disk and waits for SSH (also used after an app restart).
    public func finishFromDisk(_ vm: VirtualMachineConfig) {
        guard !phase.isWorking else { return }
        task = Task { await self.bootInstalled(vm) }
    }

    /// `message` plus QEMU's own reason when it stopped with an error.
    private func stopped(_ message: String) -> String {
        let detail = VirtualMachineService.shared.lastExitDetail
        return detail.isEmpty ? message : message + "\n" + detail
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        step = message
        stopListening()
    }

    private func run(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        startListening()
        phase = .booting
        step = "Đang boot ISO (lần đầu có thể mất vài phút)…"
        do {
            try await vms.start(vm, bootInstaller: true)
        } catch {
            if !Task.isCancelled { fail(error.localizedDescription) }
            return
        }
        if Task.isCancelled { return }
        guard await waitFor(["login:"], timeout: 25 * 60) != nil else {
            fail(vms.runState.isActive ? "Không thấy dấu nhắc đăng nhập trên console sau 25 phút." : stopped("Máy ảo đã dừng khi đang boot ISO."))
            return
        }
        phase = .loggingIn
        step = "Đăng nhập root trên console…"
        let mark = position
        type("root\n")
        guard await waitFor(["# "], timeout: 120, from: mark) != nil else {
            fail("Không đăng nhập được root trên ISO.")
            return
        }
        type("stty -echo\n")
        try? await Task.sleep(nanoseconds: 500_000_000)

        phase = .installing
        step = "Đang cài Alpine vào ổ đĩa (setup-alpine, tải gói từ mạng)…"
        guard await upload(Self.installScript(publicKey: VMGuestSSH.shared.publicKeyLine), to: "/tmp/3012-install.sh") else {
            fail(vms.runState.isActive ? "Không chép được script cài đặt qua console (xem console)." : stopped("Máy ảo đã dừng khi đang cài."))
            return
        }
        let runMark = position
        type("sh /tmp/3012-install.sh; echo 3012-DO\"\"NE-$?\n")
        guard let done = await waitFor(["3012-DONE-0", "3012-DONE-"], timeout: 60 * 60, from: runMark) else {
            fail("Cài đặt chưa xong sau 60 phút (xem console).")
            return
        }
        guard done == "3012-DONE-0" else {
            fail("setup-alpine báo lỗi (xem console phía trên).")
            return
        }

        phase = .rebooting
        step = "Đã cài xong, đang tắt máy ảo để khởi động từ ổ đĩa…"
        type("poweroff\n")
        if !(await vms.waitForExit(timeout: 180)) {
            await vms.stop(force: true)
        }
        // The saved config may have been corrected by the start preflight (SSH port, RAM): build on it.
        var installed = vms.machines.first { $0.id == vm.id } ?? vm
        installed.installed = true
        vms.update(installed)
        await bootInstalled(installed)
    }

    private func bootInstalled(_ vm: VirtualMachineConfig) async {
        let vms = VirtualMachineService.shared
        if QEMUEngine.shared.requiresRelaunch {
            phase = .needsRelaunch
            step = "Hệ thống đã nằm trên ổ đĩa. Hãy đóng hẳn Cityiscoding rồi mở lại để khởi động máy ảo từ ổ đĩa."
            stopListening()
            return
        }
        if listener == nil { startListening() }
        phase = .waitingForSSH
        step = "Đang khởi động từ ổ đĩa và chờ SSH…"
        if !vms.runState.isActive {
            do {
                try await vms.start(vm, bootInstaller: false)
            } catch {
                if QEMUEngine.shared.requiresRelaunch {
                    phase = .needsRelaunch
                    step = "Hệ thống đã nằm trên ổ đĩa. Hãy đóng hẳn Cityiscoding rồi mở lại để khởi động máy ảo từ ổ đĩa."
                } else {
                    fail(error.localizedDescription)
                }
                return
            }
        }
        guard await VMGuestSSH.shared.connect(timeout: 15 * 60) != nil else {
            fail("Máy ảo đã boot từ ổ đĩa nhưng chưa SSH được: \(VMGuestSSH.shared.status)")
            return
        }
        stopListening()
        phase = .done
        step = "Máy ảo sẵn sàng."
        _ = await AlpineRuntimeService.shared.prepare()
    }

    // MARK: - Guest scripts

    /// Runs on the live ISO as root. Uses Alpine's own installer; only the answers come from 3012.
    nonisolated static func installScript(publicKey: String) -> String {
        """
        #!/bin/sh
        # 3012 first-run install: Alpine from the ISO onto /dev/vda (sys mode, data on disk, no swap).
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
        mkdir -p /tmp/r/workspace /tmp/r/documents /tmp/r/opt/3012-ext
        for m in 9pnet_virtio 9p; do grep -qx "$m" /tmp/r/etc/modules || echo "$m" >> /tmp/r/etc/modules; done
        grep -q ' /workspace 9p ' /tmp/r/etc/fstab || cat >> /tmp/r/etc/fstab <<'EOF'
        workspace /workspace 9p trans=virtio,version=9p2000.L,msize=262144,cache=none,nofail 0 0
        documents /documents 9p trans=virtio,version=9p2000.L,msize=262144,cache=none,nofail 0 0
        ext3012 /opt/3012-ext 9p trans=virtio,version=9p2000.L,msize=262144,cache=none,nofail 0 0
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
        echo "3012: cài đặt xong"
        exit 0
        """
    }

    /// Hooks refreshed over SSH after every boot (idempotent): shares mounted, starting folder for terminal tabs,
    /// and `claude`, which installs the official npm package the first time it is typed and then runs it unchanged
    /// (the CLI does its own sign-in: Claude subscription, Console account or a gateway).
    nonisolated static let guestHooks = #"""
    set -u
    for m in 9pnet_virtio 9p; do modprobe "$m" 2>/dev/null; done
    for pair in workspace:/workspace documents:/documents ext3012:/opt/3012-ext; do
      tag=${pair%%:*}; dir=${pair#*:}
      mkdir -p "$dir"
      mountpoint -q "$dir" || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=none "$tag" "$dir" 2>/dev/null
    done
    if [ -d /opt/3012-ext/.host/app ]; then
      mkdir -p /usr/share/cursor/resources
      ln -sfn /opt/3012-ext/.host/app /usr/share/cursor/resources/app
    fi
    # Files made in /workspace or /documents while the shares did not work stayed on the VM disk, hidden under the
    # mount now: copy them into the shared folder (subfolder "tu-may-ao-<time>", visible in the Files app), then free
    # the disk copy. Runs in the background once per boot; a failed copy keeps the originals and is not retried.
    if mkdir /run/3012-migrate 2>/dev/null; then
      (
        mkdir -p /mnt/3012-rootfs /var/lib/3012
        if mount -o bind / /mnt/3012-rootfs 2>/dev/null; then
          for d in workspace documents; do
            src=/mnt/3012-rootfs/$d
            mountpoint -q "/$d" || continue
            [ -e "/var/lib/3012/migrate-failed-$d" ] && continue
            [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ] || continue
            dest="/$d/tu-may-ao-$(date +%Y%m%d-%H%M%S)"
            if mkdir -p "$dest" && cp -R "$src"/. "$dest"/; then
              rm -rf "$src"/* "$src"/.[!.]* "$src"/..?* 2>/dev/null
            else
              touch "/var/lib/3012/migrate-failed-$d"
            fi
          done
          umount /mnt/3012-rootfs
        fi
      ) </dev/null >/dev/null 2>&1 &
    fi
    # The guest's /root and /home as folders on the iPhone (Files › … › Linux › <VM>) when the app shares them
    # (tags lroot / lhome). /dev, /proc, /sys, /run and /tmp are kernel/RAM filesystems; /usr, /etc, /var stay in
    # disk.img (Linux ownership, permissions and device files cannot live on an iOS folder).
    tags=$(cat /sys/bus/virtio/drivers/9pnet_virtio/*/mount_tag 2>/dev/null | tr '\000' '\n')
    if printf '%s\n' "$tags" | grep -qx lroot; then
      # The app's SSH key must not depend on /root: files on the share are not owned by root (sshd StrictModes).
      mkdir -p /etc/ssh/authorized_keys
      if [ -s /root/.ssh/authorized_keys ]; then cat /root/.ssh/authorized_keys >> /etc/ssh/authorized_keys/root; fi
      if [ -s /etc/ssh/authorized_keys/root ]; then
        sort -u /etc/ssh/authorized_keys/root -o /etc/ssh/authorized_keys/root
        chmod 755 /etc/ssh/authorized_keys; chmod 644 /etc/ssh/authorized_keys/root
        if ! grep -q '^AuthorizedKeysFile .*/etc/ssh/authorized_keys/%u' /etc/ssh/sshd_config; then
          sed -i '/^AuthorizedKeysFile/d' /etc/ssh/sshd_config
          sed -i '1i AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u' /etc/ssh/sshd_config
          rc-service sshd reload >/dev/null 2>&1
        fi
      fi
    fi
    for pair in lroot:/root lhome:/home letc:/etc lopt:/opt lvar:/var; do
      tag=${pair%%:*}; dir=${pair#*:}
      printf '%s\n' "$tags" | grep -qx "$tag" || continue
      if [ "$tag" = lroot ] && [ ! -s /etc/ssh/authorized_keys/root ]; then continue; fi
      mountpoint -q "$dir" && continue
      tmp=/mnt/3012-$tag; mkdir -p "$tmp"
      mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=none "$tag" "$tmp" 2>/dev/null || continue
      # Recopy when the iPhone folder is empty or only has the marker (first mount raced before packages existed).
      marker="$tmp/.cityiscoding-linux"
      real=$(find "$tmp" -mindepth 1 -maxdepth 1 ! -name '.cityiscoding-linux' 2>/dev/null | head -n 1)
      if [ ! -e "$marker" ] || [ -z "$real" ]; then
        mkdir -p /mnt/3012-rootfs
        if mount -o bind / /mnt/3012-rootfs 2>/dev/null; then
          src=/mnt/3012-rootfs$dir
          if [ -d "$src" ]; then
            for f in "$src"/* "$src"/.[!.]* "$src"/..?*; do
              [ -e "$f" ] || [ -L "$f" ] || continue
              case "${f##*/}" in .npm|.cache|.3012-claude|.vscode-server) continue ;; esac
              [ -e "$tmp/${f##*/}" ] || cp -a "$f" "$tmp/" 2>/dev/null
            done
          fi
          umount /mnt/3012-rootfs 2>/dev/null
        else
          for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            case "${f##*/}" in .npm|.cache|.3012-claude|.vscode-server) continue ;; esac
            [ -e "$tmp/${f##*/}" ] || cp -a "$f" "$tmp/" 2>/dev/null
          done
        fi
        echo "Thư mục $dir của máy ảo Linux (Cityiscoding). Sửa ở đây = sửa trong máy ảo. /usr /etc /var nằm trong disk.img (Tệp → VMs)." > "$tmp/.cityiscoding-linux"
      fi
      umount "$tmp"
      mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=none "$tag" "$dir" 2>/dev/null
      grep -q "^$tag " /etc/fstab || echo "$tag $dir 9p trans=virtio,version=9p2000.L,msize=262144,cache=none,nofail 0 0" >> /etc/fstab
    done
    # The lopt share mounts /opt, which hides its child /opt/3012-ext (extensions). Re-mount the child on top of
    # the parent every refresh so "Chưa gắn được /opt/3012-ext" clears and the extension host stays reachable.
    if printf '%s\n' "$tags" | grep -qx ext3012; then
      mkdir -p /opt/3012-ext
      mountpoint -q /opt/3012-ext || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=none ext3012 /opt/3012-ext 2>/dev/null
      if [ -d /opt/3012-ext/.host/app ]; then
        mkdir -p /usr/share/cursor/resources
        ln -sfn /opt/3012-ext/.host/app /usr/share/cursor/resources/app
      fi
    fi
    # Files on the shares belong to the iPhone user, not root: let git work there.
    if command -v git >/dev/null 2>&1 && ! git config --system --get-all safe.directory 2>/dev/null | grep -qx '\*'; then
      git config --system --add safe.directory '*'
    fi
    mkdir -p /etc/profile.d /usr/local/sbin /root/.3012-claude /var/cache/npm /var/cache/pip /var/cache/xdg
    cat > /etc/profile.d/3012.sh <<'EOF'
    # Cityiscoding: terminal tabs open in the folder the app asked for.
    PS1='\[\033]7;file://localhost${PWD}\007\]\[\033[1;32m\]cityiscoding\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
    if [ -n "${A3012_CWD:-}" ] && [ -d "$A3012_CWD" ]; then cd "$A3012_CWD"; elif [ -d /workspace ]; then cd /workspace; fi
    export USE_BUILTIN_RIPGREP=0
    # Caches stay on the VM disk (fast) even when /root is a folder on the iPhone.
    export npm_config_cache=/var/cache/npm PIP_CACHE_DIR=/var/cache/pip XDG_CACHE_HOME=/var/cache/xdg
    # CLIs that open a browser (sign-in pages) ask the Cityiscoding terminal to open Safari on the iPhone.
    export BROWSER=/usr/local/bin/xdg-open
    # Claude Code's config and login on the VM disk when /root is the iPhone folder (same as the app uses).
    if awk '$2=="/root" && $3=="9p" {f=1} END {exit !f}' /proc/mounts 2>/dev/null; then export CLAUDE_CONFIG_DIR=/var/lib/cityiscoding-home/.claude; fi
    # Terminal tabs live in tmux sessions named by the app: their processes survive a dropped SSH connection,
    # the app going to the background and closing/reopening the tab view; closing the tab ends the session.
    if [ -n "${A3012_TMUX:-}" ] && [ -z "${TMUX:-}" ] && [ -t 0 ] && command -v tmux >/dev/null 2>&1; then
      exec tmux -u new-session -A -s "$A3012_TMUX" -c "$PWD"
    fi
    EOF
    cat > /etc/tmux.conf <<'EOF'
    # 3012: tmux only keeps terminal tabs alive; the app's own terminal does scrollback, selection and keys.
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
    EOF
    cat > /usr/local/bin/xdg-open <<'EOF'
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
    EOF
    chmod 755 /usr/local/bin/xdg-open
    ln -sf /usr/local/bin/xdg-open /usr/local/bin/sensible-browser
    ln -sf /usr/local/bin/xdg-open /usr/local/bin/www-browser
    command -v tmux >/dev/null 2>&1 || ( apk add --no-cache tmux </dev/null >/dev/null 2>&1 & )
    # Near real-time disk: dirty pages leave the guest after ~1 s (default 30 s) and ext4 commits every second, so a
    # killed app loses at most the last moment of writes. Data then sits in the disk image on the iPhone.
    cat > /etc/sysctl.d/3012.conf <<'EOF'
    vm.dirty_expire_centisecs = 100
    vm.dirty_writeback_centisecs = 100
    EOF
    sysctl -q -p /etc/sysctl.d/3012.conf >/dev/null 2>&1
    mount -o remount,commit=1 / 2>/dev/null
    if ! grep -q 'commit=1' /etc/fstab 2>/dev/null; then
      sed -i -E '/[[:space:]]\/[[:space:]]+ext4[[:space:]]/ s/(ext4[[:space:]]+)([^[:space:]]+)/\1\2,commit=1/' /etc/fstab 2>/dev/null
    fi
    if ! grep -q 'cityiscoding-vm-claude v1' /usr/local/sbin/claude 2>/dev/null; then
    cat > /usr/local/sbin/claude <<'EOF'
    #!/bin/sh
    # cityiscoding-vm-claude v1: installs the official Claude Code npm package on first use, then runs it unchanged.
    REAL=/usr/local/bin/claude
    D="$HOME/.3012-claude"; mkdir -p "$D"
    if [ ! -x "$REAL" ]; then
      echo "3012: đang cài Claude Code (npm install -g @anthropic-ai/claude-code)…"
      apk add --no-cache nodejs npm libgcc libstdc++ ripgrep bash util-linux-misc >/dev/null || { echo "3012: apk add thất bại"; exit 1; }
      npm install -g @anthropic-ai/claude-code || exit 1
    fi
    export USE_BUILTIN_RIPGREP=0
    "$REAL" "$@"
    RC=$?
    touch "$D/touch"
    exit $RC
    EOF
    chmod 755 /usr/local/sbin/claude
    fi
    if ! grep -q 'A3012_' /etc/ssh/sshd_config 2>/dev/null; then
      printf 'AcceptEnv LANG LC_* A3012_*\n' >> /etc/ssh/sshd_config
      rc-service sshd reload >/dev/null 2>&1
    fi
    echo hooks-ok
    """#

    public static func refreshGuestHooks() async {
        _ = await VMGuestSSH.shared.run(guestHooks, timeout: 180)
        VirtualMachineService.shared.markGuestHooksReady()
    }
}
