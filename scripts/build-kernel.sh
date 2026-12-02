#!/usr/bin/env bash
set -euo pipefail

# Builds the arm64 guest kernel (dist/Image) inside a linux/arm64 Docker container.
# Everything the PID 1 daemon needs is built in (no initramfs, no modules):
# virtio-pci/blk/net/console/rng, 9p over virtio, ext4, devtmpfs, zram swap, PL011 console.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${REPO_ROOT}/dist"
KERNEL_VERSION="${KERNEL_VERSION:-6.12.6}"
mkdir -p "${DIST_DIR}"

docker run --rm --platform linux/arm64 \
  -e KV="${KERNEL_VERSION}" \
  -v "${DIST_DIR}:/out" \
  debian:bookworm-slim bash -euxc '
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends build-essential bc bison flex libssl-dev libelf-dev \
      curl ca-certificates xz-utils cpio kmod python3 >/dev/null
    cd /tmp
    curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v${KV%%.*}.x/linux-${KV}.tar.xz" | tar -xJ
    cd "linux-${KV}"
    make -s defconfig
    c() { ./scripts/config "$@"; }
    # Guest devices
    c -e VIRTIO -e VIRTIO_PCI -e VIRTIO_BLK -e VIRTIO_NET -e VIRTIO_CONSOLE -e HW_RANDOM_VIRTIO -e VIRTIO_BALLOON
    c -e NET_9P -e NET_9P_VIRTIO -e 9P_FS -e 9P_FS_POSIX_ACL -e 9P_FS_SECURITY
    c -e EXT4_FS -e EXT4_FS_POSIX_ACL -e DEVTMPFS -e DEVTMPFS_MOUNT -e TMPFS -e TMPFS_POSIX_ACL
    c -e SERIAL_AMBA_PL011 -e SERIAL_AMBA_PL011_CONSOLE
    # zram swap (lz4 + zstd)
    c -e SWAP -e ZSMALLOC -e ZRAM -e CRYPTO_LZ4 -e CRYPTO_ZSTD -e CRYPTO_LZO
    c --set-str ZRAM_DEF_COMP lz4 -e ZRAM_DEF_COMP_LZ4
    # Smaller / faster to boot under TCG
    c -d DEBUG_INFO -d DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT -d DEBUG_INFO_BTF -e DEBUG_INFO_NONE
    c -d DRM -d SOUND -d WLAN -d BT -d MEDIA_SUPPORT -d USB_SUPPORT -d KVM -d VIRTUALIZATION
    c -d ARCH_ACTIONS -d ARCH_SUNXI -d ARCH_ALPINE -d ARCH_APPLE -d ARCH_BCM -d ARCH_BERLIN \
      -d ARCH_EXYNOS -d ARCH_K3 -d ARCH_LAYERSCAPE -d ARCH_MEDIATEK -d ARCH_MESON -d ARCH_MVEBU \
      -d ARCH_MXC -d ARCH_QCOM -d ARCH_RENESAS -d ARCH_ROCKCHIP -d ARCH_SEATTLE -d ARCH_INTEL_SOCFPGA \
      -d ARCH_SYNQUACER -d ARCH_TEGRA -d ARCH_SPRD -d ARCH_THUNDER -d ARCH_THUNDER2 -d ARCH_UNIPHIER \
      -d ARCH_VEXPRESS -d ARCH_XGENE -d ARCH_ZYNQMP -d ARCH_HISI -d ARCH_KEEMBAY -d ARCH_NXP \
      -d ARCH_NPCM -d ARCH_STM32 -d ARCH_SPARX5 -d ARCH_TESLA_FSD -d ARCH_VISCONTI -d ARCH_MA35 -d ARCH_AIROHA
    make -s olddefconfig
    for k in VIRTIO_BLK VIRTIO_NET VIRTIO_CONSOLE 9P_FS NET_9P_VIRTIO ZRAM EXT4_FS DEVTMPFS SERIAL_AMBA_PL011_CONSOLE; do
      grep -q "^CONFIG_${k}=y" .config || { echo "missing CONFIG_${k}=y"; exit 1; }
    done
    make -s -j"$(nproc)" Image
    cat arch/arm64/boot/Image > /out/Image
    cat .config > /out/kernel.config
    cat System.map > /out/System.map
  '
ls -lh "${DIST_DIR}/Image"
