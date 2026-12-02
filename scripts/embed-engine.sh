#!/usr/bin/env bash
set -euo pipefail

# Xcode "Embed Engine" run-script phase for the MobileCode app target.
# - Embeds and signs the vendored QEMU frameworks (app/Vendor/QEMU/Frameworks, see vendor-qemu-ios.sh).
# - Bundles the guest kernel (dist/Image) and base image (dist/base-debian-arm64.qcow2).
# Either piece is skipped when missing; without both, the app runs in demo mode.

REPO_ROOT="${SRCROOT}/.."
VENDOR="${SRCROOT}/Vendor/QEMU/Frameworks"
FW_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
RES_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"

if [[ -d "${VENDOR}" ]]; then
  mkdir -p "${FW_DIR}"
  for fw in "${VENDOR}"/*.framework; do
    name="$(basename "${fw}")"
    if [[ ! -d "${FW_DIR}/${name}" || "${fw}" -nt "${FW_DIR}/${name}" ]]; then
      rm -rf "${FW_DIR:?}/${name}"
      ditto "${fw}" "${FW_DIR}/${name}"
    fi
    if [[ "${CODE_SIGNING_ALLOWED:-YES}" == "YES" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
      codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --timestamp=none --generate-entitlement-der "${FW_DIR}/${name}"
    fi
  done
  echo "embedded $(ls -d "${VENDOR}"/*.framework | wc -l | tr -d ' ') QEMU frameworks"
else
  echo "warning: ${VENDOR} missing – QEMU not embedded (run scripts/vendor-qemu-ios.sh)"
fi

for f in Image base-debian-arm64.qcow2; do
  src="${REPO_ROOT}/dist/${f}"
  if [[ -f "${src}" ]]; then
    if [[ ! -f "${RES_DIR}/${f}" || "${src}" -nt "${RES_DIR}/${f}" ]]; then
      rm -f "${RES_DIR}/${f}"
      cp -c "${src}" "${RES_DIR}/${f}" 2>/dev/null || cp "${src}" "${RES_DIR}/${f}"
    fi
  else
    echo "warning: ${src} missing – guest not bundled (demo mode)"
  fi
done
