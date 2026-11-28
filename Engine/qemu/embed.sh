#!/bin/bash
# Step 2 of docs/qemu-plan.md: copy UTM's QEMU aarch64 system emulator (JIT build) and every framework it links
# into the built Cityiscoding.app, plus the EFI firmware it boots with.
#
# Usage: Engine/qemu/embed.sh <path/to/Cityiscoding.app> [<cache dir>]
#
# The UTM IPA is downloaded once per lock file (the workflow caches <cache dir>), verified against the SHA-256 in
# utm.lock and only read: nothing from it is executed on the build machine. QEMU is GPL-2.0; SOURCE.txt in the app
# points at the exact source (utmapp/qemu at the UTM tag).
set -euo pipefail

APP="${1:?usage: embed.sh <Cityiscoding.app> [cache dir]}"
CACHE="${2:-${RUNNER_TEMP:-/tmp}/qemu-engine-cache}"
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/utm.lock"

ARCHS="${QEMU_ARCHS:-aarch64}"
IPA="$CACHE/UTM-${UTM_TAG}.ipa"
mkdir -p "$CACHE"
if [ ! -f "$IPA" ] || ! echo "${UTM_JIT_SHA256}  $IPA" | shasum -a 256 -c - >/dev/null 2>&1; then
  echo "Downloading UTM ${UTM_TAG} (${UTM_JIT_ASSET})"
  curl -fsSL --retry 3 -o "$IPA.part" "https://github.com/utmapp/UTM/releases/download/${UTM_TAG}/${UTM_JIT_ASSET}"
  echo "${UTM_JIT_SHA256}  $IPA.part" | shasum -a 256 -c -
  mv "$IPA.part" "$IPA"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" 'Payload/*/Frameworks/*' 'Payload/*/qemu/*' -d "$WORK"
UTM_APP="$(ls -d "$WORK"/Payload/*.app | head -n 1)"

TARGETS=""
for A in $ARCHS; do TARGETS="$TARGETS qemu-$A-softmmu"; done
# shellcheck disable=SC2086
python3 -I "$HERE/closure.py" "$UTM_APP" $TARGETS > "$WORK/closure.txt"
grep -E '^(TOTAL|MISSING)' "$WORK/closure.txt"
if grep -q '^MISSING' "$WORK/closure.txt"; then
  echo "::error::QEMU dependency closure is incomplete"
  exit 1
fi
LIST="$(tail -n 1 "$WORK/closure.txt" | python3 -I -c 'import json,sys; print("\n".join(json.load(sys.stdin)["frameworks"]))')"

mkdir -p "$APP/Frameworks"
for NAME in $LIST; do
  if [ -d "$UTM_APP/Frameworks/$NAME.framework" ]; then
    rm -rf "$APP/Frameworks/$NAME.framework"
    cp -R "$UTM_APP/Frameworks/$NAME.framework" "$APP/Frameworks/"
    # UTM's signature is replaced by the 3012 signature when the app is signed.
    rm -rf "$APP/Frameworks/$NAME.framework/_CodeSignature"
  elif [ -f "$UTM_APP/Frameworks/$NAME" ]; then
    cp "$UTM_APP/Frameworks/$NAME" "$APP/Frameworks/"
  fi
done

# Firmware: the aarch64 "virt" board boots ISOs and installed disks through EDK2 (UEFI). The vars template is
# copied per VM so boot entries survive reboots.
mkdir -p "$APP/qemu"
for F in edk2-aarch64-code.fd edk2-arm-vars.fd; do
  if [ -f "$UTM_APP/qemu/$F" ]; then cp "$UTM_APP/qemu/$F" "$APP/qemu/"; else echo "::warning::firmware $F not found in UTM"; fi
done
# Graphical VMs: EDK2 with a ramfb driver (see utm.lock), already padded to the 64 MiB pflash size.
EDK2_NAME="qemu-efi-aarch64_${EDK2_DEB_VERSION}_all.deb"
EDK2_DEB="$CACHE/$EDK2_NAME"
if [ ! -f "$EDK2_DEB" ] || ! echo "${EDK2_DEB_SHA256}  $EDK2_DEB" | shasum -a 256 -c - >/dev/null 2>&1; then
  echo "Downloading $EDK2_NAME"
  curl -fsSL --retry 3 -o "$EDK2_DEB.part" "https://deb.debian.org/debian/pool/main/e/edk2/$EDK2_NAME" \
    || curl -fsSL --retry 3 -o "$EDK2_DEB.part" "https://snapshot.debian.org/archive/debian/${EDK2_DEB_SNAPSHOT}/pool/main/e/edk2/$EDK2_NAME"
  echo "${EDK2_DEB_SHA256}  $EDK2_DEB.part" | shasum -a 256 -c -
  mv "$EDK2_DEB.part" "$EDK2_DEB"
fi
mkdir -p "$WORK/edk2"
(
  cd "$WORK/edk2"
  ar -x "$EDK2_DEB" data.tar.xz
  tar -xf data.tar.xz ./usr/share/AAVMF/AAVMF_CODE.no-secboot.fd ./usr/share/AAVMF/AAVMF_VARS.fd
)
cp "$WORK/edk2/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd" "$APP/qemu/edk2-desktop-code.fd"
cp "$WORK/edk2/usr/share/AAVMF/AAVMF_VARS.fd" "$APP/qemu/edk2-desktop-vars.fd"
# The VNC display of graphical VMs needs a keyboard layout file.
mkdir -p "$APP/qemu/keymaps"
if [ -f "$UTM_APP/qemu/keymaps/en-us" ]; then cp "$UTM_APP/qemu/keymaps/en-us" "$APP/qemu/keymaps/"; else echo "::warning::keymaps/en-us not found in UTM"; fi
# ramfb's option ROM.
if [ -f "$UTM_APP/qemu/vgabios-ramfb.bin" ]; then cp "$UTM_APP/qemu/vgabios-ramfb.bin" "$APP/qemu/"; else echo "::warning::vgabios-ramfb.bin not found in UTM"; fi
# No-JIT engine: UTM SE's aarch64 emulator (QEMU with the threaded TCG interpreter, same QEMU version and the
# same dependency versions as the JIT build; every symbol it imports is exported by the frameworks copied above).
# It is renamed qemu-tci-aarch64 (install name and bundle id too) so the two images never share an identity; the
# app loads one of them per process. QEMU_TCI=0 leaves it out.
TCI_EMBEDDED=""
if [ "${QEMU_TCI:-1}" = "1" ] && echo " $ARCHS " | grep -q " aarch64 "; then
  SE_IPA="$CACHE/UTM-SE-${UTM_TAG}.ipa"
  if [ ! -f "$SE_IPA" ] || ! echo "${UTM_SE_SHA256}  $SE_IPA" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "Downloading UTM ${UTM_TAG} (${UTM_SE_ASSET})"
    curl -fsSL --retry 3 -o "$SE_IPA.part" "https://github.com/utmapp/UTM/releases/download/${UTM_TAG}/${UTM_SE_ASSET}"
    echo "${UTM_SE_SHA256}  $SE_IPA.part" | shasum -a 256 -c -
    mv "$SE_IPA.part" "$SE_IPA"
  fi
  mkdir -p "$WORK/se"
  unzip -q "$SE_IPA" 'Payload/*/Frameworks/qemu-aarch64-softmmu.framework/*' -d "$WORK/se"
  SE_FW="$(ls -d "$WORK"/se/Payload/*.app/Frameworks/qemu-aarch64-softmmu.framework | head -n 1)"
  DEST="$APP/Frameworks/qemu-tci-aarch64.framework"
  rm -rf "$DEST"
  mkdir -p "$DEST"
  cp "$SE_FW/qemu-aarch64-softmmu" "$DEST/qemu-tci-aarch64"
  cp "$SE_FW/Info.plist" "$DEST/Info.plist"
  plutil -replace CFBundleExecutable -string qemu-tci-aarch64 "$DEST/Info.plist"
  plutil -replace CFBundleIdentifier -string com.cityiscoding.qemu-tci-aarch64 "$DEST/Info.plist"
  plutil -replace CFBundleName -string qemu-tci-aarch64 "$DEST/Info.plist" 2>/dev/null || true
  codesign --remove-signature "$DEST/qemu-tci-aarch64" 2>/dev/null || true
  install_name_tool -id @rpath/qemu-tci-aarch64.framework/qemu-tci-aarch64 "$DEST/qemu-tci-aarch64"
  codesign --force --sign - --timestamp=none "$DEST"
  TCI_EMBEDDED=" + qemu-tci-aarch64 (UTM SE, no JIT)"
fi

{
  echo "QEMU system emulators ($ARCHS) from UTM ${UTM_TAG} (JIT build)${TCI_EMBEDDED}."
  echo "QEMU is licensed under the GNU GPL v2. Source: https://github.com/utmapp/qemu (the branch used by UTM ${UTM_TAG})."
  echo "UTM (Apache-2.0): https://github.com/utmapp/UTM/tree/${UTM_TAG}"
  echo "EDK2 firmware for graphical VMs (BSD-2-Clause-Patent): Debian edk2 ${EDK2_DEB_VERSION}, https://tracker.debian.org/pkg/edk2"
} > "$APP/qemu/SOURCE.txt"

# Sign the nested code first (codesign --deep on the app does not reliably reach loose dylibs).
for NAME in $LIST; do
  if [ -d "$APP/Frameworks/$NAME.framework" ]; then
    codesign --force --sign - --timestamp=none "$APP/Frameworks/$NAME.framework"
  elif [ -f "$APP/Frameworks/$NAME" ]; then
    codesign --force --sign - --timestamp=none "$APP/Frameworks/$NAME"
  fi
done

du -sh "$APP/Frameworks" "$APP/qemu"
echo "Embedded: $(echo $LIST | tr '\n' ' ')${TCI_EMBEDDED}"
