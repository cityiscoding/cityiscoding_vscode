#!/usr/bin/env bash
# Builds the on-device Alpine runtime (macOS only):
#   Runtime/dist/ios/*.a            iSH kernel + emulator + 3012 bridge for iphoneos arm64
#   Runtime/dist/alpine-rootfs.zip  Alpine minirootfs converted to iSH "fakefs" (+3012 overlay)
# It also builds the macOS-host emulator and runs the bridge self-test against the rootfs.
# Env: ALPINE_BRANCH (default from alpine.lock), HOST_ONLY=1 (stop after self-test, used by compat CI).
set -euo pipefail

RT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=/dev/null
source "$RT/ish.lock"
# shellcheck source=/dev/null
source "$RT/alpine.lock"
BRANCH="${ALPINE_BRANCH:-$ALPINE_BRANCH_DEFAULT}"
KEY="${BRANCH//./_}"
WORK="${RUNTIME_WORK:-$RT/.work/$BRANCH}"
DIST="$RT/dist"
mkdir -p "$WORK" "$DIST/ios"
cd "$WORK"

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

say "Dependencies"
for pkg in meson ninja llvm lld libarchive pkg-config; do
  brew list --formula "$pkg" >/dev/null 2>&1 || NEED="${NEED:-} $pkg"
done
if [ -n "${NEED:-}" ]; then HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install $NEED; fi
export PATH="$(brew --prefix lld)/bin:$PATH"
export PKG_CONFIG_PATH="$(brew --prefix libarchive)/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

say "iSH @ ${ISH_SHA:0:10}"
if [ ! -d ish-src/.git ]; then
  git init -q ish-src
  git -C ish-src fetch -q --depth 1 "$ISH_REPO" "$ISH_SHA"
  git -C ish-src checkout -q FETCH_HEAD
fi
ISH="$WORK/ish-src"
mkdir -p "$ISH/bridge"
cp "$RT"/bridge/a3012_* "$ISH/bridge/"
if ! grep -q a3012bridge "$ISH/meson.build"; then
  cat >> "$ISH/meson.build" <<'EOF'

# --- 3012 additions ---
libish_bridge = static_library('a3012bridge', ['bridge/a3012_bridge.c'], include_directories: includes)
if not meson.is_cross_build()
    resolv = cc.find_library('resolv', required: false)
    executable('a3012_selftest', ['bridge/a3012_selftest.c'], link_with: [libish_bridge], dependencies: [ish, resolv], include_directories: includes)
    executable('a3012_run', ['bridge/a3012_run.c'], link_with: [libish_bridge], dependencies: [ish, resolv], include_directories: includes)
endif
EOF
fi

say "Alpine minirootfs $BRANCH"
VERSION_VAR="ALPINE_VERSION_$KEY"; SHA_VAR="ALPINE_SHA256_$KEY"
BASE="https://dl-cdn.alpinelinux.org/alpine/$BRANCH/releases/x86"
if [ -n "${!VERSION_VAR:-}" ]; then
  VER="${!VERSION_VAR}"; SHA="${!SHA_VAR}"
else  # unlocked branch (compat experiments): trust the CDN
  VER=$(curl -fsS "$BASE/latest-releases.yaml" | awk '/flavor: alpine-minirootfs/{f=1} f&&/version:/{print $2; exit}')
  SHA=$(curl -fsS "$BASE/alpine-minirootfs-$VER-x86.tar.gz.sha256" | awk '{print $1}')
fi
TAR="alpine-minirootfs-$VER-x86.tar.gz"
[ -f "$TAR" ] || curl -fsSL -o "$TAR" "$BASE/$TAR"
echo "$SHA  $TAR" | shasum -a 256 -c -
python3 "$RT/scripts/make_rootfs.py" "$TAR" rootfs.tar.gz "$RT/overlay" "$BRANCH"

say "Host build (macOS) for fakefsify + self-test"
# Apple libc fortify aborts (__chk_fail_overflow) on benign overlapping/oversized copies inside iSH
[ -d host ] || meson setup host "$ISH" --buildtype=debugoptimized -Db_ndebug=false -Dc_args=-D_FORTIFY_SOURCE=0
ninja -C host ish tools/fakefsify a3012_selftest a3012_run

say "Convert rootfs to fakefs"
rm -rf fakefs fakefs-test ws tmp
host/tools/fakefsify rootfs.tar.gz fakefs
cp -R fakefs fakefs-test
mkdir -p ws tmp
echo host-file-content > ws/host.txt

say "Emulator smoke test (stock ish CLI)"
rm -rf fakefs-smoke && cp -R fakefs fakefs-smoke
rc=0
host/ish -f "$WORK/fakefs-smoke" /bin/sh -c 'uname -a; echo smoke-ok' || rc=$?
[ "$rc" -eq 0 ] || echo "WARNING: stock ish CLI exited with $rc (host emulator issue, not the bridge)"

say "Bridge self-test on the macOS host"
rc=0
host/a3012_selftest "$WORK/fakefs-test" "$WORK/ws" "$WORK/tmp" || rc=$?
if [ "$rc" -ne 0 ]; then
  say "Self-test FAILED (exit $rc) - collecting diagnostics"
  if command -v lldb >/dev/null 2>&1; then
    rm -rf fakefs-test tmp && cp -R fakefs fakefs-test && mkdir -p tmp
    lldb --batch -o "settings set auto-confirm true" -o run -o "bt all" \
      -- host/a3012_selftest "$WORK/fakefs-test" "$WORK/ws" "$WORK/tmp" 2>&1 | head -250 || true
  fi
  exit 1
fi

if [ "${HOST_ONLY:-0}" = "1" ]; then say "HOST_ONLY: done"; exit 0; fi

say "iOS (iphoneos arm64) static libraries"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
cat > cross-ios.txt <<EOF
[binaries]
c = ['clang']
ar = 'ar'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[built-in options]
c_args = ['-arch', 'arm64', '-isysroot', '$SDK', '-miphoneos-version-min=15.0', '-D_FORTIFY_SOURCE=0']
c_link_args = ['-arch', 'arm64', '-isysroot', '$SDK', '-miphoneos-version-min=15.0']

[properties]
needs_exe_wrapper = true
EOF
export CC_FOR_BUILD="clang"
[ -d ios ] || meson setup ios "$ISH" --cross-file cross-ios.txt --buildtype=debugoptimized -Db_ndebug=false
ninja -C ios libish.a libish_emu.a libfakefs.a liba3012bridge.a
cp ios/libish.a ios/libish_emu.a ios/libfakefs.a ios/liba3012bridge.a "$DIST/ios/"

say "Package rootfs"
rm -f "$DIST/alpine-rootfs.zip"
(cd fakefs && zip -qry "$DIST/alpine-rootfs.zip" .)
echo "alpine $VER ($BRANCH) ish ${ISH_SHA:0:10}" > "$DIST/VERSION"
ls -lh "$DIST" "$DIST/ios"
