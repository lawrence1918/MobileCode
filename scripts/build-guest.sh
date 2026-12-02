#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_ROOT}/dist/guest-bin"
mkdir -p "${OUT_DIR}"

cd "${REPO_ROOT}/guest/pid1"
echo "==> Cross-compiling mobilecode-init and mobilecode-hook for linux/arm64..."
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "${OUT_DIR}/mobilecode-init" ./cmd/mobilecode-init
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "${OUT_DIR}/mobilecode-hook" ./cmd/mobilecode-hook

ls -lh "${OUT_DIR}/mobilecode-init" "${OUT_DIR}/mobilecode-hook"
