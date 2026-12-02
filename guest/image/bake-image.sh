#!/usr/bin/env bash
set -euo pipefail

# Mac CI Image Baker for MobileCode Layer 1
# Produces:
#   - dist/base-debian-arm64.qcow2 (read-only compressed backing image, target < 150MB)
#   - dist/user-overlay.qcow2      (clean CoW writable overlay pointing to base)
#
# Prerequisites on macOS CI:
#   - Docker Desktop / OrbStack with linux/arm64 buildx
#   - qemu-img (`brew install qemu`)
#   - e2fsprogs (`brew install e2fsprogs` for `mke2fs -d`)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIST_DIR="${REPO_ROOT}/dist"
IMAGE_TAG="mobilecode-debian-arm64:latest"
RAW_SIZE_MB="${RAW_SIZE_MB:-1024}"
MAX_QCOW2_MB=150

mkdir -p "${DIST_DIR}"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

echo "==> [1/5] Building Debian Bookworm Slim ARM64 rootfs via Docker..."
docker buildx build \
  --platform linux/arm64 \
  --load \
  -f "${REPO_ROOT}/guest/image/Dockerfile" \
  -t "${IMAGE_TAG}" \
  "${REPO_ROOT}"

echo "==> [2/5] Exporting rootfs tarball from container..."
CONTAINER_ID="$(docker create --platform linux/arm64 "${IMAGE_TAG}")"
trap 'docker rm -f "${CONTAINER_ID}" >/dev/null 2>&1 || true; rm -rf "${WORK_DIR}"' EXIT

ROOTFS_DIR="${WORK_DIR}/rootfs"
mkdir -p "${ROOTFS_DIR}"
docker export "${CONTAINER_ID}" | tar -xf - -C "${ROOTFS_DIR}"

echo "==> [3/5] Packing ext4 filesystem image (${RAW_SIZE_MB}MB sparse)..."
RAW_IMG="${WORK_DIR}/base-debian-arm64.raw"
MKE2FS_BIN="$(command -v mke2fs || echo "/opt/homebrew/opt/e2fsprogs/sbin/mke2fs")"
if [[ ! -x "${MKE2FS_BIN}" ]]; then
  echo "ERROR: mke2fs not found. Install via: brew install e2fsprogs" >&2
  exit 1
fi

truncate -s "${RAW_SIZE_MB}M" "${RAW_IMG}"
"${MKE2FS_BIN}" -t ext4 -d "${ROOTFS_DIR}" -L mobilecode-root -O "^has_journal" -m 0 "${RAW_IMG}"

echo "==> [4/5] Converting to zstd-compressed QCOW2 v3 backing image..."
BASE_QCOW2="${DIST_DIR}/base-debian-arm64.qcow2"
OVERLAY_QCOW2="${DIST_DIR}/user-overlay.qcow2"

qemu-img convert -f raw -O qcow2 -c -o compression_type=zstd,compat=1.1 "${RAW_IMG}" "${BASE_QCOW2}"

echo "==> [5/5] Generating default CoW user-overlay.qcow2..."
rm -f "${OVERLAY_QCOW2}"
qemu-img create -f qcow2 -F qcow2 -b "base-debian-arm64.qcow2" "${OVERLAY_QCOW2}"

SIZE_BYTES=$(stat -f%z "${BASE_QCOW2}" 2>/dev/null || stat -c%s "${BASE_QCOW2}")
SIZE_MB=$(( SIZE_BYTES / 1024 / 1024 ))
echo "==> Done! base-debian-arm64.qcow2 size: ${SIZE_MB} MB"

if (( SIZE_MB > MAX_QCOW2_MB )); then
  echo "WARNING: Compressed base image (${SIZE_MB} MB) exceeds ${MAX_QCOW2_MB} MB budget!" >&2
  exit 2
fi
