#!/usr/bin/env bash
set -euo pipefail

# Vendors UTM's prebuilt iOS QEMU (qemu-aarch64-softmmu.framework, QEMU 10 "utm-edition" with the
# iOS 26 TXM JIT handshake) and its @rpath dependency closure into app/Vendor/QEMU/Frameworks.
#
#   scripts/vendor-qemu-ios.sh <path-to>/sysroot-ios-arm64
#
# The sysroot comes from UTM's CI artifact "Sysroot-ios-arm64" (https://github.com/utmapp/UTM, Apache-2.0;
# QEMU itself is GPL-2.0). The frameworks have no Info.plist, which iOS requires for embedded bundles,
# so one is generated for each.

SYSROOT="${1:?usage: $0 <sysroot-ios-arm64>}"
SRC="${SYSROOT}/Frameworks"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${REPO_ROOT}/app/Vendor/QEMU/Frameworks"
rm -rf "${DEST}"
mkdir -p "${DEST}"

closure=()
todo=("qemu-aarch64-softmmu")
while ((${#todo[@]})); do
  f="${todo[0]}"; todo=("${todo[@]:1}")
  [[ " ${closure[*]-} " == *" ${f} "* ]] && continue
  closure+=("${f}")
  while read -r dep; do
    [[ -n "${dep}" && "${dep}" != "${f}" ]] && todo+=("${dep}")
  done < <(otool -L "${SRC}/${f}.framework/${f}" | sed -n 's#^[[:space:]]*@rpath/\([^/]*\)\.framework/.*#\1#p')
done

for f in "${closure[@]}"; do
  ditto "${SRC}/${f}.framework" "${DEST}/${f}.framework"
  id="com.mobilecode.vendor.$(echo "${f}" | tr -c 'A-Za-z0-9.\n' '-')"
  cat > "${DEST}/${f}.framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>${f}</string>
  <key>CFBundleIdentifier</key><string>${id}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>${f}</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
  <key>MinimumOSVersion</key><string>15.0</string>
</dict>
</plist>
PLIST
  rm -rf "${DEST}/${f}.framework/_CodeSignature"
done
echo "vendored ${#closure[@]} frameworks into ${DEST} ($(du -sh "${DEST}" | cut -f1))"
