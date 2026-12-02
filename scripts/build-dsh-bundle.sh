#!/usr/bin/env bash
# Builds a self-contained, zero-compilation, slimmed Linux ARM64 (glibc) bundle of
# DeepSeek Harness (@deepseek-ai/dsh) + official prebuilt Node.js 24 runtime for MobileCode.
#
# Runs natively on macOS or Linux (no Docker, no mobile device, no C/C++ compiler required):
# all 4 linux-arm64 native addons ship prebuilt N-API .node binaries on npm.
#
# Output:
#   dist/dsh-bundle/dsh-linux-arm64-<DSH_VERSION>.tar.gz
#   dist/dsh-bundle/SHA256SUMS.txt
#
# Usage:
#   scripts/build-dsh-bundle.sh
#   DSH_VERSION=0.2.2-rc.5 SLIM_OPTIONAL=1 scripts/build-dsh-bundle.sh

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:${PATH}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DSH_VERSION="${DSH_VERSION:-0.2.2-rc.5}"
NODE_VER="${NODE_VER:-v24.23.0}"
NODE_SHA256="${NODE_SHA256:-bf65da170e4379961830989f2ae8e56cc537797ff836568da955ea66a267a7fd}"
SLIM_OPTIONAL="${SLIM_OPTIONAL:-1}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/dist/dsh-bundle}"

for tool in curl tar npm file; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing required tool: $tool" >&2; exit 1; }
done

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

STAGE="${WORK}/bundle"
mkdir -p "${STAGE}/node/bin" "${STAGE}/app" "${STAGE}/bin" "${OUT_DIR}"

echo "==> [1/5] Downloading official prebuilt Node ${NODE_VER} (linux-arm64)..."
NODE_TGZ="${WORK}/node.tar.gz"
curl -fL --progress-bar "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-arm64.tar.gz" -o "${NODE_TGZ}"
ACTUAL_NODE_SHA="$(sha256_file "${NODE_TGZ}")"
if [ "${ACTUAL_NODE_SHA}" != "${NODE_SHA256}" ]; then
  echo "SHA-256 mismatch for Node ${NODE_VER}: expected ${NODE_SHA256}, got ${ACTUAL_NODE_SHA}" >&2
  exit 1
fi
tar -xzf "${NODE_TGZ}" --strip-components=2 -C "${STAGE}/node/bin" "node-${NODE_VER}-linux-arm64/bin/node"
chmod 755 "${STAGE}/node/bin/node"
rm -f "${NODE_TGZ}"
file "${STAGE}/node/bin/node" | grep -q "ELF 64-bit.*ARM aarch64" || {
  echo "Unexpected Node binary format: $(file "${STAGE}/node/bin/node")" >&2
  exit 1
}

echo "==> [2/5] Installing @deepseek-ai/dsh@${DSH_VERSION} for linux-arm64-glibc (--ignore-scripts)..."
printf '{"name":"mobilecode-dsh","private":true}\n' > "${STAGE}/app/package.json"
(
  cd "${STAGE}/app"
  npm install \
    --ignore-scripts \
    --omit=dev \
    --os=linux \
    --cpu=arm64 \
    --libc=glibc \
    --no-audit \
    --no-fund \
    --cache "${WORK}/npm-cache" \
    "@deepseek-ai/dsh@${DSH_VERSION}"
)
rm -rf "${WORK}/npm-cache" "${STAGE}/app/package-lock.json"

echo "==> [3/5] Verifying prebuilt linux-arm64 native addons..."
REQUIRED_ADDONS=(
  "node-pty/prebuilds/linux-arm64/pty.node"
  "@deepseek-ai/node-addon-system-linux-arm64/bin/glibc/system.node"
  "@koromix/koffi-linux-arm64/linux_arm64/koffi.node"
  "node-addon-require-builtin-linux-arm64-gnu/prebuilt/linux-arm64-gnu-napi-v9.node"
)
for rel in "${REQUIRED_ADDONS[@]}"; do
  full="${STAGE}/app/node_modules/${rel}"
  if [ ! -f "${full}" ]; then
    echo "Missing required linux-arm64 native addon: ${rel}" >&2
    exit 1
  fi
  file "${full}" | grep -q "ELF 64-bit.*ARM aarch64" || {
    echo "Native addon is not Linux ARM64 ELF: ${rel} -> $(file "${full}")" >&2
    exit 1
  }
  echo "  ✓ ${rel}"
done

echo "==> [4/5] Slimming non-runtime artifacts (maps, .d.ts, TS src, foreign prebuilds)..."
BEFORE_SIZE="$(du -sh "${STAGE}/app/node_modules" | awk '{print $1}')"

rm -rf \
  "${STAGE}/app/node_modules/node-pty/prebuilds/darwin-arm64" \
  "${STAGE}/app/node_modules/node-pty/prebuilds/darwin-x64" \
  "${STAGE}/app/node_modules/node-pty/prebuilds/linux-x64" \
  "${STAGE}/app/node_modules/node-pty/prebuilds/win32-arm64" \
  "${STAGE}/app/node_modules/node-pty/prebuilds/win32-x64" \
  "${STAGE}/app/node_modules/@deepseek-ai/libreoffice-kit/frame-forwarding/prebuilds"

if [ "${SLIM_OPTIONAL}" = "1" ]; then
  # Office WASM preview (~145 MB) & SenseVoice ASR (~39 MB) are lazy-loaded optional features.
  rm -rf \
    "${STAGE}/app/node_modules/@deepseek-ai/libreoffice-kit-wasm" \
    "${STAGE}/app/node_modules/sherpa-onnx-linux-arm64"
fi

find "${STAGE}/app/node_modules" -type f \
  \( -name '*.map' -o -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' -o -name '*.tsbuildinfo' \) \
  -delete
find "${STAGE}/app/node_modules/@deepseek-ai" -type d -name src -prune -exec rm -rf {} +
find "${STAGE}/app/node_modules/node-pty/prebuilds" -type f -name 'spawn-helper' -exec chmod 755 {} + 2>/dev/null || true

AFTER_SIZE="$(du -sh "${STAGE}/app/node_modules" | awk '{print $1}')"
echo "  node_modules: ${BEFORE_SIZE} -> ${AFTER_SIZE}"

cat > "${STAGE}/bin/dsh" <<'EOF'
#!/bin/sh
SELF="$0"
while [ -L "$SELF" ]; do
  TARGET="$(readlink "$SELF")"
  case "$TARGET" in
    /*) SELF="$TARGET" ;;
    *) SELF="$(dirname "$SELF")/$TARGET" ;;
  esac
done
BASE="$(cd "$(dirname "$SELF")/.." && pwd)"
export PATH="${BASE}/node/bin:${PATH}"
exec "${BASE}/node/bin/node" "${BASE}/app/node_modules/@deepseek-ai/dsh/lib/bin.js" "$@"
EOF
chmod 755 "${STAGE}/bin/dsh"

cat > "${STAGE}/MANIFEST.json" <<EOF
{
  "package": "@deepseek-ai/dsh",
  "dshVersion": "${DSH_VERSION}",
  "nodeVersion": "${NODE_VER}",
  "platform": "linux-arm64-glibc",
  "slimOptional": ${SLIM_OPTIONAL},
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF

echo "==> [5/5] Packing clean Linux-compatible tarball..."
ARCHIVE_NAME="dsh-linux-arm64-${DSH_VERSION}.tar.gz"
ARCHIVE_PATH="${OUT_DIR}/${ARCHIVE_NAME}"
TAR_FLAGS=()
if tar --help 2>&1 | grep -q -- '--no-xattrs'; then
  TAR_FLAGS+=(--no-xattrs)
fi
if tar --help 2>&1 | grep -q -- '--no-mac-metadata'; then
  TAR_FLAGS+=(--no-mac-metadata)
fi
COPYFILE_DISABLE=1 tar ${TAR_FLAGS[@]+"${TAR_FLAGS[@]}"} -czf "${ARCHIVE_PATH}" -C "${STAGE}" node app bin MANIFEST.json

ARCHIVE_SHA="$(sha256_file "${ARCHIVE_PATH}")"
printf '%s  %s\n' "${ARCHIVE_SHA}" "${ARCHIVE_NAME}" > "${OUT_DIR}/SHA256SUMS.txt"

echo
echo "==> Done!"
ls -lh "${ARCHIVE_PATH}" "${OUT_DIR}/SHA256SUMS.txt"
cat "${OUT_DIR}/SHA256SUMS.txt"
