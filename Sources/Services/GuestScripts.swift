import Foundation

/// Shell scripts that run inside the terminal VM. Kept apart from the Swift services (and free of iOS imports) so
/// they can be extracted and tested against real Alpine / Debian userlands.
public enum GuestScripts {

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

    /// Everything the app keeps up to date inside the VM; runs over SSH after every boot and is idempotent.
    /// `vmName` picks the system folders older builds had moved out of this VM's disk.
    public static func hooks(vmName: String) -> String {
        let safe = vmName.filter { $0.isLetter || $0.isNumber || "-_ .".contains($0) }
        return """
        A3012_VM_NAME='\(safe)'

        """
            + hooksShares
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
            + "if [ \"$OS_ID\" != alpine ]; then\n"
            + GuestToolScripts.install(GuestToolScripts.aptHeal, at: "/usr/local/sbin/cityiscoding-apt-heal", tag: "A3012_APT_HEAL")
            + GuestToolScripts.install(GuestToolScripts.nodeLTS, at: "/usr/local/sbin/cityiscoding-node-lts", tag: "A3012_NODE_LTS")
            // Machines installed before this fix: point their sources where the files are.
            + "/usr/local/sbin/cityiscoding-apt-heal --sources-only\n"
            + "fi\n"
            + "if [ \"$OS_ID\" = alpine ]; then\n"
            + "mkdir -p /usr/local/bin\ncat > /usr/local/bin/apt <<'A3012_APT'\n" + aptOnAlpine + "\nA3012_APT\n"
            + "chmod 755 /usr/local/bin/apt; ln -sf /usr/local/bin/apt /usr/local/bin/apt-get\n"
            + "else\n"
            + "cat > /usr/local/bin/apk <<'A3012_APK'\n" + apkOnDebian + "\nA3012_APK\n"
            + "chmod 755 /usr/local/bin/apk\n"
            + "fi\n"
            + hooksSystem
    }

    private static let hooksShares = #"""
    set -u
    OS_ID=$(. /etc/os-release 2>/dev/null; echo "${ID:-alpine}")
    reload_sshd() {
      {
        if command -v systemctl >/dev/null 2>&1 && { systemctl reload ssh || systemctl reload sshd; }; then :
        elif command -v rc-service >/dev/null 2>&1 && rc-service sshd reload; then :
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
    if ! grep -qi '^PerSourcePenaltyExemptList' /etc/ssh/sshd_config 2>/dev/null &&
       { "$SSHD_BIN" -T 2>/dev/null | grep -qi '^persourcepenalt' || grep -aqi persourcepenaltyexemptlist "$SSHD_BIN" 2>/dev/null; }; then
      cp /etc/ssh/sshd_config /etc/ssh/sshd_config.3012bak
      sed -i '1i PerSourcePenaltyExemptList 10.0.2.0/24,127.0.0.0/8' /etc/ssh/sshd_config
      if "$SSHD_BIN" -t 2>/dev/null; then reload_sshd; else mv /etc/ssh/sshd_config.3012bak /etc/ssh/sshd_config; fi
      rm -f /etc/ssh/sshd_config.3012bak
    fi
    for m in 9pnet_virtio 9p; do modprobe "$m" 2>/dev/null; done
    # Older builds shared /etc, /opt, /var, /root, /home and /workspace; their fstab lines must go
    # (projects now live directly in /root, which the hooks below mount).
    if grep -qE '^(lroot|lhome|letc|lopt|lvar|workspace)[[:space:]]' /etc/fstab 2>/dev/null; then
      sed -i -E '/^(lroot|lhome|letc|lopt|lvar|workspace)[[:space:]]/d' /etc/fstab
    fi
    # cache=mmap lets tools map files on the shares (SQLite WAL, bundlers); changes still show on the iPhone at once.
    sed -i -E '/[[:space:]]9p[[:space:]]/ s/cache=none/cache=mmap/' /etc/fstab 2>/dev/null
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
    if mount -o bind / /mnt/3012-rootfs 2>/dev/null; then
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
        if ! "$SSHD" -T 2>/dev/null | grep -i '^authorizedkeysfile' | grep -q '/etc/ssh/authorized_keys/%u'; then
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
    if command -v git >/dev/null 2>&1 && ! git config --system --get-all safe.directory 2>/dev/null | grep -qx '\*'; then
      git config --system --add safe.directory '*'
    fi

    """#

    private static let hooksProfile = #"""
    mkdir -p /etc/profile.d /usr/local/sbin /root/.3012-claude /var/cache/npm /var/cache/pip /var/cache/xdg
    cat > /etc/profile.d/3012.sh <<'A3012_PROFILE'
    # Cityiscoding: terminal tabs open in the folder the app asked for.
    PS1='\[\033]7;file://localhost${PWD}\007\]\[\033[1;32m\]cityiscoding\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
    # bash dotfiles often replace PS1; keep reporting the folder to the app anyway.
    [ -n "${BASH_VERSION:-}" ] && PROMPT_COMMAND='printf "\033]7;file://localhost%s\007" "$PWD"'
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

    private static let hooksSystem = #"""
    # Debian / Ubuntu installs on an emulated CPU: no fsync per unpacked file, no translations or documentation
    # (copyright files stay), no index diffs.
    if command -v dpkg >/dev/null 2>&1 && [ -d /etc/apt/apt.conf.d ]; then
      mkdir -p /etc/dpkg/dpkg.cfg.d
      printf '%s\n' force-unsafe-io 'path-exclude=/usr/share/doc/*' 'path-include=/usr/share/doc/*/copyright' \
        'path-exclude=/usr/share/man/*' 'path-exclude=/usr/share/locale/*' 'path-include=/usr/share/locale/locale.alias' \
        > /etc/dpkg/dpkg.cfg.d/90-cityiscoding
      printf '%s\n' 'Acquire::Languages "none";' 'Acquire::PDiffs "false";' 'Acquire::Retries "3";' \
        > /etc/apt/apt.conf.d/90-cityiscoding
    fi
    # Base tools terminal tabs rely on (one background transaction).
    need=
    for t in tmux sudo; do command -v "$t" >/dev/null 2>&1 || need="$need $t"; done
    [ -n "$need" ] && ( apk --wait 600 add --no-cache $need </dev/null >/var/log/3012-base.log 2>&1 & )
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
    for u in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service \
             man-db.timer e2scrub_all.timer motd-news.timer snapd.service snapd.socket snapd.seeded.service fwupd.service \
             fwupd-refresh.timer multipathd.service multipathd.socket ModemManager.service udisks2.service apport.service \
             apparmor.service systemd-networkd-wait-online.service e2scrub_reap.service; do
      systemctl mask --now "$u" >/dev/null 2>&1
    done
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
    say "[4/4] sudo, git, tmux… (cần mạng / needs network)"
    """#

    private static let cloudFirstBootTail = #"""
    failed() {
      say "3012-CLOUD-FAILED: $*"
      exit 1
    }
    /usr/local/sbin/cityiscoding-apt-heal || failed "apt update failed; check network and repositories"
    apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends sudo git curl ca-certificates tmux socat rsync procps psmisc nano less unzip ||
      failed "apt install failed; check package errors and network"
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
