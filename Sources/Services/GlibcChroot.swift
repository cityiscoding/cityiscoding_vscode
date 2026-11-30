import Foundation

/// A minimal Debian userland (`bookworm-slim` rootfs from Debian's official debuerreotype artifacts, checked against
/// its OCI layer digest) at `/opt/cityiscoding-glibc` in the terminal VM. Official CLIs that only ship glibc Linux
/// builds (GitHub Copilot CLI, Cursor CLI) run there through a `chroot` wrapper; Alpine itself is musl.
enum GlibcChroot {
    static let root = "/opt/cityiscoding-glibc"

    /// Shell (runs as root in Alpine): makes sure the rootfs exists and has the VM's CA certificates.
    /// Sets `R` to the rootfs path. Exits 8 when the rootfs cannot be fetched or verified.
    nonisolated static let ensureScript = #"""
R=/opt/cityiscoding-glibc
if [ ! -x "$R/bin/bash" ]; then
  case "$(uname -m)" in aarch64|arm64) GDEB=dist-arm64v8 ;; x86_64|amd64) GDEB=dist-amd64 ;; *) echo "Kiến trúc không hỗ trợ: $(uname -m)"; exit 4 ;; esac
  GT=$(mktemp -d)
  echo "Cài Debian tối giản (bookworm-slim, ~28 MB) để chạy bản glibc chính thức…"
  RB="https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/$GDEB/bookworm/slim/oci/blobs"
  curl -fsL --retry 3 -o "$GT/manifest.json" "$RB/image-manifest.json" || { echo "Không tải được manifest Debian"; rm -rf "$GT"; exit 8; }
  DIG=$(tr -d '\n' < "$GT/manifest.json" | sed 's/.*"layers":\[//' | grep -o 'sha256:[0-9a-f]\{64\}' | head -n 1 | cut -d: -f2)
  [ -n "$DIG" ] || { echo "Không đọc được digest rootfs Debian"; rm -rf "$GT"; exit 8; }
  curl -fL --retry 3 -s -o "$GT/rootfs.tar.gz" "$RB/rootfs.tar.gz" || { echo "Không tải được rootfs Debian"; rm -rf "$GT"; exit 8; }
  echo "$DIG  $GT/rootfs.tar.gz" | sha256sum -c - >/dev/null 2>&1 || { echo "Sai SHA256 rootfs Debian, huỷ cài."; rm -rf "$GT"; exit 8; }
  echo "Rootfs Debian khớp SHA256."
  rm -rf "$R.part"; mkdir -p "$R.part"
  tar -xzf "$GT/rootfs.tar.gz" -C "$R.part" 2>/dev/null || { echo "Giải nén rootfs Debian thất bại"; rm -rf "$R.part" "$GT"; exit 8; }
  rm -rf "$R" "$GT"; mv "$R.part" "$R"
fi
[ -s /etc/ssl/certs/ca-certificates.crt ] || apk --wait 120 add --no-cache ca-certificates >/dev/null 2>&1
mkdir -p "$R/etc/ssl/certs"
cp -f /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt" 2>/dev/null
"""#

    /// Body of a wrapper script: binds the VM folders into the rootfs, refreshes DNS/CA files and execs `$1` (a
    /// program inside the rootfs) with the remaining arguments in the caller's working directory.
    nonisolated static let wrapperBody = #"""
R=/opt/cityiscoding-glibc
bind() {
  [ -e "$1" ] || return 0
  mkdir -p "$R$1"
  mountpoint -q "$R$1" 2>/dev/null && ls "$R$1" >/dev/null 2>&1 && return 0
  umount -l "$R$1" 2>/dev/null
  mount --bind "$1" "$R$1" 2>/dev/null
}
mountpoint -q "$R/proc" 2>/dev/null || { mkdir -p "$R/proc"; mount -t proc proc "$R/proc" 2>/dev/null; }
for p in /sys /dev /dev/pts /dev/shm /tmp /root /home /workspace /documents /var/cache /var/lib/cityiscoding-home; do bind "$p"; done
mkdir -p /var/lib/cityiscoding-home /var/cache/xdg
export HOME="${A3012_AGENT_HOME:-/var/lib/cityiscoding-home}" TMPDIR=/tmp XDG_CACHE_HOME=/var/cache/xdg XDG_DATA_HOME=/var/cache/xdg XDG_STATE_HOME=/var/cache/xdg
cp -f /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null
cp -f /etc/hosts "$R/etc/hosts" 2>/dev/null
mkdir -p "$R/etc/ssl/certs"
[ /etc/ssl/certs/ca-certificates.crt -nt "$R/etc/ssl/certs/ca-certificates.crt" ] && cp -f /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt" 2>/dev/null
[ -x /usr/local/bin/xdg-open ] && { mkdir -p "$R/usr/local/bin"; cp -f /usr/local/bin/xdg-open "$R/usr/local/bin/xdg-open" 2>/dev/null; }
WD="$(pwd)"
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt SSL_CERT_DIR=/etc/ssl/certs NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
[ -x "$R/usr/local/bin/xdg-open" ] && export BROWSER=/usr/local/bin/xdg-open
PROG="$1"; shift
exec chroot "$R" /bin/sh -c 'cd "$1" 2>/dev/null || cd "${HOME:-/root}"; P="$2"; shift 2; exec "$P" "$@"' chroot-run "$WD" "$PROG" "$@"
"""#
}
