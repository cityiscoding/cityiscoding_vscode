import Foundation

/// Scripts installed into the terminal VM that keep its package manager, Node.js and Claude Code working.
/// Foundation only, so they can be exercised outside the app.
public enum GuestToolScripts {

    /// Keeps apt usable on systems whose mirrors have moved on.
    /// - Debian 11 is past its end of life: security.debian.org still lists its fixes but no longer has the files, so
    ///   installing git, curl, sudo, python3… failed with 404 (a new VM ended up without any of them). The same index
    ///   and the files are on archive.debian.org. `--sources-only` does just this, without the network.
    /// - An optional suite the mirrors removed (`bullseye-backports` added by hand) no longer fails the update.
    /// `A3012_APT_ETC` / `A3012_OS_RELEASE` point it at test files.
    public static let aptHeal = #"""
    #!/bin/sh
    # cityiscoding-apt-heal v2
    export DEBIAN_FRONTEND=noninteractive
    ETC=${A3012_APT_ETC:-/etc/apt}
    OSR=${A3012_OS_RELEASE:-/etc/os-release}
    CODE=$(. "$OSR" 2>/dev/null; echo "${VERSION_CODENAME:-}")
    STAMP=${A3012_APT_STAMP:-/var/lib/apt/3012-updated}
    # The tools install, node-deps and node-lts each call this, often at once: two `apt-get update` side by side
    # cost twice the CPU on an emulated machine. One run at a time; a run that waited is done when the other one
    # finished an update after it was asked for.
    OK=/var/lib/3012/apt-heal-ok
    if [ -z "${A3012_APT_ETC:-}" ] && [ "${1:-}" != --sources-only ] && command -v flock >/dev/null 2>&1; then
      mkdir -p /var/lock "${OK%/*}"
      began=$(date +%s)
      exec 8>/var/lock/cityiscoding-apt-heal.lock
      if ! flock -n 8; then
        echo "Cityiscoding: đang có một lần cập nhật apt khác, chờ… / another apt update is running, waiting…"
        flock -w 1800 8 || exit 1
        if [ "$(cat "$OK" 2>/dev/null || echo 0)" -ge "$began" ] 2>/dev/null; then
          echo "Cityiscoding: danh sách gói vừa được cập nhật / package lists were just updated"
          exit 0
        fi
      fi
    fi
    # The tools job skips its own `apt update` while $STAMP is fresh: the first boot's update counts (it ran a
    # second full update minutes after this one).
    updated() { [ -z "${A3012_APT_ETC:-}" ] && { date +%s > "$OK"; touch "$STAMP"; } 2>/dev/null; exit 0; }
    if [ "$CODE" = bullseye ]; then
      moved=
      for f in "$ETC"/sources.list "$ETC"/sources.list.d/*.list "$ETC"/sources.list.d/*.sources "$ETC"/mirrors/*.list; do
        [ -f "$f" ] || continue
        grep -qE 'https?://(security|deb)\.debian\.org/debian-security' "$f" || continue
        sed -i -E 's#https?://(security|deb)\.debian\.org/debian-security/?#http://archive.debian.org/debian-security#g' "$f" && moved=1
      done
      if [ -n "$moved" ]; then
        echo "Cityiscoding: Debian 11 đã hết hỗ trợ, kho bảo mật chuyển sang archive.debian.org / security archive moved"
        rm -f "$STAMP"
      fi
    fi
    # Ubuntu for arm64 comes from ports.ubuntu.com, one site that is far from many users. Once per system the mirror
    # that answers fastest from this VM is chosen (all of them carry Ubuntu's signed lists, which apt checks).
    PORTS=http://ports.ubuntu.com/ubuntu-ports
    MIRRORS="$PORTS http://mirrors.aliyun.com/ubuntu-ports http://mirrors.tuna.tsinghua.edu.cn/ubuntu-ports
      http://mirrors.ustc.edu.cn/ubuntu-ports http://mirrors.huaweicloud.com/ubuntu-ports
      http://ftp.tsukuba.wide.ad.jp/Linux/ubuntu-ports http://ftp.udx.icscoe.jp/Linux/ubuntu-ports
      http://mirror.aarnet.edu.au/pub/ubuntu/ports"
    MARK=/var/lib/3012/apt-mirror-v1
    sources_with() { grep -l "$1" "$ETC"/sources.list "$ETC"/sources.list.d/*.list "$ETC"/sources.list.d/*.sources 2>/dev/null; }
    fastest() {
      if command -v python3 >/dev/null 2>&1; then
        python3 -I - "$CODE" $MIRRORS <<'A3012_PICK'
    import os, sys, urllib.request
    from concurrent.futures import ThreadPoolExecutor, as_completed
    code, mirrors = sys.argv[1], sys.argv[2:]
    def fetch(m):
        with urllib.request.urlopen(m + "/dists/" + code + "/InRelease", timeout=5) as r:
            r.read()
        return m
    # The same file from every mirror at once: the first one to deliver it whole is the fastest.
    pool = ThreadPoolExecutor(len(mirrors))
    try:
        for f in as_completed([pool.submit(fetch, m) for m in mirrors], timeout=8):
            if f.exception() is None:
                print(f.result())
                break
    except Exception:
        pass
    sys.stdout.flush()
    os._exit(0)
    A3012_PICK
      elif command -v curl >/dev/null 2>&1; then
        for m in $MIRRORS; do
          t=$(curl -fso /dev/null -w '%{time_total}' --max-time 5 "$m/dists/$CODE/InRelease") && echo "$t $m"
        done | sort -n | head -n 1 | cut -d' ' -f2
      fi
    }
    if [ -z "${A3012_APT_ETC:-}" ] && [ ! -e "$MARK" ] && [ -n "$CODE" ] && [ -n "$(sources_with "$PORTS")" ]; then
      best=$(fastest)
      mkdir -p "${MARK%/*}"
      if [ -n "$best" ] && [ "$best" != "$PORTS" ]; then
        sed -i "s#$PORTS#$best#g" $(sources_with "$PORTS")
        rm -f "$STAMP"
        echo "Cityiscoding: dùng mirror nhanh nhất / fastest mirror: $best"
      fi
      # An unreachable network picks nothing: try again next time.
      [ -n "$best" ] && echo "$best" > "$MARK"
    fi
    [ "${1:-}" = --sources-only ] && exit 0
    TMPDIR_3012=$(mktemp -d) || exit 1
    LOG=$TMPDIR_3012/update.log
    trap 'rm -rf "$TMPDIR_3012"' EXIT
    update() {
      # tee streams progress while retaining the apt exit status (POSIX sh has no pipefail).
      FIFO=$TMPDIR_3012/update.fifo
      mkfifo "$FIFO" || return 1
      tee "$LOG" < "$FIFO" &
      reader=$!
      LC_ALL=C apt-get -o DPkg::Lock::Timeout=900 -o Acquire::Retries=3 update > "$FIFO" 2>&1
      rc=$?
      wait "$reader"
      rm -f "$FIFO"
      return $rc
    }
    # "E: The repository '<uri> <suite> Release' no longer has a Release file." (only printed for a real 404)
    gone() {
      sed -n -E "s/^E: The repository '.* ([^ ]+) Release' (no longer has|does not have) a Release file\.$/\1/p" "$LOG" | sort -u
    }
    drop_suite() {
      s=$1
      for f in "$ETC"/sources.list "$ETC"/sources.list.d/*.list; do
        [ -f "$f" ] || continue
        awk -v s="$s" '($1 == "deb" || $1 == "deb-src") {
            i = 2
            if ($i ~ /^\[/) { while (i <= NF && $i !~ /\]$/) i++; i++ }
            if ($(i + 1) == s) { print "# cityiscoding: suite removed from the mirrors: " $0; next }
          }
          { print }' "$f" > "$f.cityiscoding" && cat "$f.cityiscoding" > "$f"
        rm -f "$f.cityiscoding"
      done
      for f in "$ETC"/sources.list.d/*.sources; do
        [ -f "$f" ] || continue
        awk -v s="$s" '/^Suites:/ {
            out = "Suites:"; n = 0
            for (i = 2; i <= NF; i++) if ($i != s) { out = out " " $i; n++ }
            if (n == 0) { print; print "Enabled: no" } else print out
            next
          }
          { print }' "$f" > "$f.cityiscoding" && cat "$f.cityiscoding" > "$f"
        rm -f "$f.cityiscoding"
      done
    }
    # A first boot cut short leaves dpkg half configured, and then every install fails.
    [ -z "${A3012_APT_ETC:-}" ] && dpkg --configure -a > /dev/null 2>&1
    update && updated
    # The chosen mirror failed: back to Ubuntu's own site.
    picked=$(cat "$MARK" 2>/dev/null)
    if [ -n "$picked" ] && [ "$picked" != "$PORTS" ] && [ -n "$(sources_with "$picked")" ]; then
      echo "Cityiscoding: mirror $picked lỗi, quay về / failed, back to $PORTS"
      sed -i "s#$picked#$PORTS#g" $(sources_with "$picked")
      echo "$PORTS" > "$MARK"
      update && updated
    fi
    changed=
    for s in $(gone); do
      case "$s" in
        "$CODE-backports"|"$CODE-updates")
          echo "Cityiscoding: kho '$s' không còn trên máy chủ, tắt kho này / suite removed from the mirrors, disabling it"
          drop_suite "$s"; changed=1 ;;
      esac
    done
    [ -n "$changed" ] || exit 100
    update && updated
    exit 1
    """#

    /// Debian 11 ships Node 12, which current tools cannot run on: install the official Node.js 22 LTS build
    /// (checksum verified) when the distribution has nothing from Node 18 on.
    public static let nodeLTS = #"""
    #!/bin/sh
    # cityiscoding-node-lts v1
    NEED=18
    DIR=/opt/cityiscoding-node
    major() { printf '%s' "$1" | sed -E 's/^[^0-9]*([0-9]+:)?v?([0-9]+).*/\2/'; }
    # The links and the two global tools are checked on every run: an install cut short (app closed, machine
    # stopped) left Node in place but never got yarn and typescript.
    finish() {
      mkdir -p /usr/local/bin
      for b in node npm npx corepack; do [ -e "$DIR/bin/$b" ] && ln -sfn "$DIR/bin/$b" "/usr/local/bin/$b"; done
      [ -x /usr/local/bin/yarn ] && [ -x /usr/local/bin/tsc ] && return 0
      PATH="/usr/local/bin:$PATH" /usr/local/bin/npm install -g --no-fund --no-audit yarn typescript >/dev/null 2>&1 ||
        echo "Cityiscoding: chưa cài được yarn / typescript, sẽ thử lại / will retry" >&2
    }
    [ -x "$DIR/bin/node" ] && { finish; exit 0; }
    # A recent enough Node that is already there (with npm) is left alone.
    if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
      have=$(major "$(node --version 2>/dev/null)")
      [ "${have:-0}" -ge $NEED ] 2>/dev/null && exit 0
    fi
    [ "$(uname -m)" = aarch64 ] || exit 0
    # The official build is one download with npm inside. The distribution's `npm` pulls hundreds of small node-*
    # packages, which take very long to unpack on an emulated CPU (and Debian 11's Node is too old anyway).
    if ! command -v curl >/dev/null 2>&1 || ! command -v xz >/dev/null 2>&1; then
      /usr/local/sbin/cityiscoding-apt-heal || exit 1
      apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends curl ca-certificates xz-utils || exit 1
    fi
    echo "Cityiscoding: cài Node.js 22 LTS chính thức / installing official Node.js 22 LTS"
    BASE=https://nodejs.org/dist/latest-v22.x
    T=$(mktemp -d /var/tmp/cityiscoding-node.XXXXXX) || exit 1
    trap 'rm -rf "$T"' EXIT
    curl -fsSL --retry 3 -o "$T/SHASUMS256.txt" "$BASE/SHASUMS256.txt" || exit 1
    file=$(awk '$2 ~ /-linux-arm64\.tar\.xz$/ {print $2; exit}' "$T/SHASUMS256.txt")
    [ -n "$file" ] || exit 1
    curl -fsSL --retry 3 -o "$T/$file" "$BASE/$file" || exit 1
    (cd "$T" && grep " $file\$" SHASUMS256.txt | sha256sum -c - >/dev/null) || { echo "Cityiscoding: Node.js tải về sai checksum" >&2; exit 1; }
    rm -rf "$DIR.new"
    mkdir -p "$DIR.new" && tar -xJf "$T/$file" -C "$DIR.new" --strip-components=1 || exit 1
    # Global packages go to /usr/local, which is on PATH.
    mkdir -p "$DIR.new/etc" && echo 'prefix=/usr/local' > "$DIR.new/etc/npmrc"
    rm -rf "$DIR" && mv "$DIR.new" "$DIR" || exit 1
    finish
    /usr/local/bin/node --version
    """#

    /// Installs or updates the official Claude Code with Anthropic's native installer (https://claude.ai/install.sh),
    /// kept on the VM disk (the VM's home is a folder shared with the iPhone). Alpine too: the installer picks the
    /// linux-arm64-musl build, which needs libgcc, libstdc++ and the system ripgrep. Until 8.7.0 Alpine used the npm
    /// package; its 400 MB platform binary often failed to download in the VM and npm skips a failed optional
    /// dependency, leaving a 500-byte stub that only prints "claude native binary not installed" (sign-in exit 1).
    public static let claudeInstall = #"""
    #!/bin/sh
    # cityiscoding-claude-install v2 [--update]
    H=/var/lib/cityiscoding-home
    NATIVE=$H/.local/bin/claude
    say() { echo "Cityiscoding: $*"; }
    mkdir -p "$H" /var/lock
    # A real program is tens of MB; the npm package's stub is a 500-byte script.
    big() { [ -x "$1" ] && [ "$(wc -c < "$1" 2>/dev/null || echo 0)" -gt 1000000 ]; }
    installed() { big "$NATIVE"; }
    if command -v flock >/dev/null 2>&1; then
      exec 9>/var/lock/cityiscoding-claude.lock
      if ! flock -n 9; then
        say "đang có một lần cài Claude Code khác, chờ…"
        flock -w 2400 9 || { say "chờ quá lâu"; exit 1; }
        [ "${1:-}" != --update ] && installed && exit 0
      fi
    fi
    if [ -f /etc/alpine-release ]; then
      say "cài thư viện cho Claude Code (libgcc, libstdc++, ripgrep)…"
      apk --wait 900 add --no-cache libgcc libstdc++ ripgrep bash curl util-linux-misc || { say "cài gói thất bại"; exit 1; }
      # The npm copy of earlier builds: a stub when its platform binary never arrived. It sits ahead on PATH.
      if [ -e /usr/local/lib/node_modules/@anthropic-ai/claude-code ] && ! big /usr/local/bin/claude; then
        say "gỡ bản npm hỏng (thiếu chương trình chính)…"
        rm -rf /usr/local/lib/node_modules/@anthropic-ai/claude-code /usr/local/bin/claude
      fi
    elif ! command -v curl >/dev/null 2>&1 || ! command -v bash >/dev/null 2>&1; then
      say "cài curl…"
      /usr/local/sbin/cityiscoding-apt-heal >/dev/null 2>&1
      apt-get -o DPkg::Lock::Timeout=900 install -y --no-install-recommends curl ca-certificates bash || { say "không cài được curl"; exit 1; }
    fi
    free=$(df -Pk "$H" | awk 'NR==2 {print $4}')
    [ "${free:-0}" -ge 1000000 ] || say "ổ đĩa máy ảo còn dưới 1 GB, việc cài có thể thất bại"
    F=$(mktemp /var/tmp/claude-install.XXXXXX) || exit 1
    say "đang tải trình cài chính thức của Claude Code…"
    curl -fsSL --retry 3 --connect-timeout 30 -o "$F" https://claude.ai/install.sh || { say "không tải được trình cài (kiểm tra mạng)"; rm -f "$F"; exit 1; }
    if ! head -n 1 "$F" | grep -q '^#!'; then
      say "máy chủ trả về nội dung không phải trình cài (mạng chặn, hoặc khu vực chưa được hỗ trợ)"
      rm -f "$F"; exit 1
    fi
    say "đang cài Claude Code (bản tải lớn, máy ảo giả lập CPU nên có thể mất nhiều phút)…"
    ( while sleep 15; do
        mb=$(du -smc "$H/.claude/downloads" "$H/.local/share/claude" 2>/dev/null | awk 'END {print $1+0}')
        say "đang cài Claude Code… ${mb} MB đã ghi"
      done ) 9>&- &
    beat=$!
    env -u CLAUDE_CONFIG_DIR -u DISABLE_UPDATES HOME="$H" bash "$F" < /dev/null
    rc=$?
    kill "$beat" 2>/dev/null
    rm -f "$F"
    if [ $rc -ne 0 ] || ! big "$NATIVE"; then
      say "cài Claude Code thất bại (mã $rc). Máy ảo cần đủ RAM: tắt bớt tiến trình, hoặc tăng RAM trong cài đặt máy ảo."
      exit 1
    fi
    say "đã cài Claude Code"
    """#

    /// What `claude` is in the VM: the official program, run unchanged. The marker in the second line is how the
    /// boot hooks know whether the one on the disk is current.
    public static let claudeWrapperMarker = "cityiscoding-vm-claude v4"
    public static let claudeWrapper = #"""
    #!/bin/sh
    # cityiscoding-vm-claude v4: runs the official Claude Code unchanged; installs it first when it is missing.
    NATIVE=/var/lib/cityiscoding-home/.local/bin/claude
    big() { [ -x "$1" ] && [ "$(wc -c < "$1" 2>/dev/null || echo 0)" -gt 1000000 ]; }
    real() {
      if big "$NATIVE"; then echo "$NATIVE"
      elif [ -f /etc/alpine-release ] && big /usr/local/bin/claude; then echo /usr/local/bin/claude
      else return 1; fi
    }
    if [ "${1:-}" = --cityiscoding-installed ]; then real >/dev/null; exit; fi
    case "${1:-}" in
      update|upgrade|install) exec /usr/local/sbin/cityiscoding-claude-install --update ;;
    esac
    if ! real >/dev/null; then
      # A version or status question never starts an installation.
      case "${1:-} ${2:-}" in
        "--version "*|"-v "*|"auth status"*) echo "Claude Code chưa được cài trên máy ảo này." >&2; exit 127 ;;
      esac
      /usr/local/sbin/cityiscoding-claude-install >&2 || exit 1
    fi
    REAL=$(real) || exit 1
    # Only disposable caches move off the shared home; never move or inspect authentication files.
    if [ -z "${XDG_CACHE_HOME:-}" ]; then
      export XDG_CACHE_HOME=/var/cache/cityiscoding-claude
      mkdir -p "$XDG_CACHE_HOME"; chmod 700 "$XDG_CACHE_HOME" 2>/dev/null
    fi
    D="$HOME/.3012-claude"; mkdir -p "$D"
    if [ -f /etc/alpine-release ]; then export USE_BUILTIN_RIPGREP=0; else unset USE_BUILTIN_RIPGREP; fi
    # Updates go through cityiscoding-claude-install, which keeps the program on the VM disk.
    [ "$REAL" = "$NATIVE" ] && export DISABLE_AUTOUPDATER=1 DISABLE_INSTALLATION_CHECKS=1
    "$REAL" "$@"
    RC=$?
    touch "$D/touch"
    exit $RC
    """#

    /// The first wrapper installed the npm package with the distribution's npm; on Debian / Ubuntu that leftover sits
    /// at /usr/local/bin/claude, ahead of the new wrapper on PATH, and cannot run on an old Node. Removed once, when
    /// the wrapper is upgraded. `A3012_USR_LOCAL` points it at a test folder.
    public static let removeNpmClaude = #"""
    if [ "$OS_ID" != alpine ]; then
      U=${A3012_USR_LOCAL:-/usr/local}
      case "$(readlink -f "$U/bin/claude" 2>/dev/null)" in
        */lib/node_modules/@anthropic-ai/claude-code/*) rm -rf "$U/lib/node_modules/@anthropic-ai/claude-code" "$U/bin/claude" ;;
      esac
    fi
    """#

    /// Writes `body` to `path` and makes it executable (for the boot hooks and the first boot).
    static func install(_ body: String, at path: String, tag: String) -> String {
        "cat > \(path) <<'\(tag)'\n\(body)\n\(tag)\nchmod 755 \(path)\n"
    }
}
