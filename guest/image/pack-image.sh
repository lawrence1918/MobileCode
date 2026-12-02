#!/usr/bin/env bash
set -euo pipefail

# Packs an already-built rootfs Docker image into dist/base-debian-arm64.qcow2.
# Runs mke2fs / qemu-img inside a linux/arm64 container so file ownership (root:root) is preserved
# and no host tools beyond Docker are needed.
#
#   IMAGE_TAG=mobilecode-debian-arm64:latest RAW_SIZE_MB=4096 guest/image/pack-image.sh

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIST_DIR="${REPO_ROOT}/dist"
IMAGE_TAG="${IMAGE_TAG:-mobilecode-debian-arm64:latest}"
RAW_SIZE_MB="${RAW_SIZE_MB:-4096}"
mkdir -p "${DIST_DIR}"

CID="$(docker create --platform linux/arm64 "${IMAGE_TAG}")"
trap 'docker rm -f "${CID}" >/dev/null 2>&1 || true' EXIT

docker export "${CID}" | docker run --rm -i --platform linux/arm64 \
  -e RAW_SIZE_MB="${RAW_SIZE_MB}" -v "${DIST_DIR}:/out" debian:bookworm-slim bash -euc '
    apt-get update -qq && apt-get install -y -qq --no-install-recommends e2fsprogs qemu-utils >/dev/null
    mkdir /rootfs && tar -xpf - -C /rootfs --numeric-owner
    rm -f /rootfs/.dockerenv
    truncate -s "${RAW_SIZE_MB}M" /tmp/root.raw
    mke2fs -q -t ext4 -d /rootfs -L mobilecode-root -O ^has_journal -m 0 /tmp/root.raw
    qemu-img convert -f raw -O qcow2 -c -o compression_type=zstd,compat=1.1,cluster_size=65536 \
      /tmp/root.raw /out/base-debian-arm64.qcow2
    qemu-img info /out/base-debian-arm64.qcow2 | head -6
  '
ls -lh "${DIST_DIR}/base-debian-arm64.qcow2"
