#!/usr/bin/env bash
set -euo pipefail

# Development replacement for StikDebug: launches MobileCode stopped on a paired device, attaches
# Xcode's lldb, answers QEMU's `brk #0x69` JIT request (see lldb_jit.py) and detaches.
#
#   scripts/run-device-jit.sh <device-udid> [brk|detach] [bundle-id]
#
#   brk     stay attached until QEMU's `brk #0x69`, prepare the region, detach (StikDebug UTM script)
#   detach  attach and detach immediately (classic JIT enable: CS_DEBUGGED without tracing)

UDID="${1:?usage: $0 <device-udid> [brk|detach] [bundle-id]}"
MODE="${2:-brk}"
BUNDLE="${3:-com.gcr8f42zh4.mobilecode}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -t mcjit)"

xcrun devicectl device process launch --terminate-existing --start-stopped \
  --device "${UDID}" --json-output "${TMP}" "${BUNDLE}" >/dev/null
PID="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"]["process"]["processIdentifier"])' "${TMP}")"
rm -f "${TMP}"
echo "launched ${BUNDLE} stopped as pid ${PID}"

xcrun lldb --batch \
  -o "device list" \
  -o "device select ${UDID}" \
  -o "device process attach -p ${PID}" \
  -o "command script import ${HERE}/lldb_jit.py" \
  -o "$([[ "${MODE}" == detach ]] && echo mc_detach || echo mc_jit)"
