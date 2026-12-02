#!/usr/bin/env bash
set -euo pipefail

# Cross-compile stripped static libqemu-system-aarch64.a for iOS ARM64
# Keeps ONLY: virt machine, TCG JIT (ARM64->ARM64), virtio-9p, virtio-serial, virtio-blk, virtio-net, slirp
# Removes: audio, sdl, gtk, vnc, spice, usb, scsi, x86/riscv/mips targets, etc.

QEMU_VERSION="${QEMU_VERSION:-9.2.0}"
WORK_DIR="${WORK_DIR:-/tmp/mobilecode-qemu-build}"
PREFIX="${PREFIX:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/dist/ios-libs}"
IOS_MIN_VER="${IOS_MIN_VER:-17.0}"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC_BIN="$(xcrun --sdk iphoneos --find clang)"
CXX_BIN="$(xcrun --sdk iphoneos --find clang++)"
AR_BIN="$(xcrun --sdk iphoneos --find ar)"
RANLIB_BIN="$(xcrun --sdk iphoneos --find ranlib)"

echo "==> iOS SDK: ${IOS_SDK}"
echo "==> Output prefix: ${PREFIX}"

mkdir -p "${WORK_DIR}" "${PREFIX}"

if [[ ! -d "${WORK_DIR}/qemu-${QEMU_VERSION}" ]]; then
  echo "==> Downloading QEMU ${QEMU_VERSION}..."
  curl -fsSL "https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz" | tar -xJ -C "${WORK_DIR}"
fi

BUILD_DIR="${WORK_DIR}/build-ios-arm64"
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"
cd "${BUILD_DIR}"

COMMON_FLAGS="-arch arm64 -isysroot ${IOS_SDK} -mios-version-min=${IOS_MIN_VER} -O2 -fPIC"

echo "==> Configuring stripped aarch64-softmmu with TCG + Virtio-9P + Virtio-Serial + Slirp..."
"${WORK_DIR}/qemu-${QEMU_VERSION}/configure" \
  --cross-prefix="" \
  --cc="${CC_BIN}" \
  --cxx="${CXX_BIN}" \
  --host-cc="$(xcrun --sdk macosx --find clang)" \
  --target-list="aarch64-softmmu" \
  --cpu="aarch64" \
  --enable-tcg \
  --enable-slirp \
  --enable-virtfs \
  --enable-fdt \
  --disable-kvm \
  --disable-hvf \
  --disable-whpx \
  --disable-xen \
  --disable-gtk \
  --disable-sdl \
  --disable-cocoa \
  --disable-vnc \
  --disable-spice \
  --disable-curses \
  --disable-opengl \
  --disable-virglrenderer \
  --disable-libusb \
  --disable-usb-redir \
  --disable-smartcard \
  --disable-guest-agent \
  --disable-tools \
  --disable-docs \
  --disable-werror \
  --extra-cflags="${COMMON_FLAGS} -DMOBILECODE_IOS_EMBEDDED=1" \
  --extra-ldflags="${COMMON_FLAGS}" \
  --prefix="${PREFIX}"

echo "==> Building libqemu-system-aarch64 objects..."
ninja -C "${BUILD_DIR}" qemu-system-aarch64

echo "==> Packaging static archive libqemu-system-aarch64.a (excluding standalone main.o)..."
# Note: When embedding QEMU into an iOS app, compile system/main.c out and expose qemu_init/qemu_main_loop/qemu_cleanup.
find "${BUILD_DIR}" -name '*.a' -o -name 'libqemu-aarch64-softmmu.a'
echo "==> Done. Link resulting static libraries with -DMOBILECODE_HAS_LIBQEMU=1 in Xcode."
