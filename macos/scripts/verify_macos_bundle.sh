#!/usr/bin/env bash
set -euo pipefail

# 校验 macOS PurePaste.app 的稳定签名身份与 DMG 内容一致性：
# 严禁 Signature=adhoc 与 cdhash 退化，确保覆盖升级永久不掉辅助功能与 Keychain 权限。
OUT_DIR="${1:?Usage: verify_macos_bundle.sh <artifacts-macos-dir>}"
EXPECTED_AUTHORITY="${PUREPASTE_SIGNING_IDENTITY:-Mac Development: git-blame-cat Self-Signed}"
APP_PATH="${OUT_DIR}/PurePaste.app"

if [[ ! -d "${APP_PATH}" ]]; then
  echo "Error: 未找到 ${APP_PATH}" >&2
  exit 1
fi

binary_archs="$(lipo -archs "${APP_PATH}/Contents/MacOS/PurePaste")"
if [[ "${binary_archs}" != "arm64" ]]; then
  echo "Error: 预期产出纯 arm64 二进制，实际为 '${binary_archs}'。" >&2
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
APP_SCHEMA="${APP_PATH}/Contents/Resources/schema.sql"
if [[ ! -f "${APP_SCHEMA}" ]]; then
  echo "Error: 缺少 ${APP_SCHEMA}，应用启动将无法初始化数据库。" >&2
  exit 1
fi
if ! cmp -s "${ROOT_DIR}/spec/schema.sql" "${APP_SCHEMA}"; then
  echo "Error: ${APP_SCHEMA} 与权威 spec/schema.sql 不一致。" >&2
  exit 1
fi
if strings "${APP_PATH}/Contents/MacOS/PurePaste" | grep -Fq "could not load resource bundle:"; then
  echo "Error: 检测到 SwiftPM Bundle.module 致命硬编码查找逻辑，拒绝发布。" >&2
  exit 1
fi

# macOS CI 虚拟机在 DMG 刚生成后偶发因 diskimagesiod / Spotlight 占用报 Resource temporarily unavailable，做有界退避重试。
run_hdiutil_with_retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if "$@"; then
      return 0
    fi
    if [[ "${attempt}" -lt 5 ]]; then
      echo "Notice: $* 第 ${attempt} 次失败，${attempt} 秒后重试..." >&2
      sleep "${attempt}"
    fi
  done
  return 1
}

codesign --verify --deep --strict --verbose=2 "${APP_PATH}"

signature_details="$(codesign --display --verbose=4 "${APP_PATH}" 2>&1)"
if grep -Fq 'Signature=adhoc' <<< "${signature_details}"; then
  echo "Error: 检测到 ad-hoc 签名，拒绝发布（会导致升级丢失辅助功能与 Keychain 权限）。" >&2
  exit 1
fi
if ! grep -Fxq "Authority=${EXPECTED_AUTHORITY}" <<< "${signature_details}"; then
  echo "Error: 预期签名身份 '${EXPECTED_AUTHORITY}'，实际签名详情：" >&2
  echo "${signature_details}" >&2
  exit 1
fi

designated_requirement="$(codesign --display --requirements - "${APP_PATH}" 2>&1)"
if grep -Fq 'cdhash ' <<< "${designated_requirement}"; then
  echo "Error: Designated Requirement 退化为单次构建 cdhash，拒绝发布。" >&2
  exit 1
fi
if ! grep -Fq 'identifier "com.purepaste.app"' <<< "${designated_requirement}"; then
  echo "Error: Designated Requirement 缺少 Bundle ID com.purepaste.app。" >&2
  exit 1
fi

shopt -s nullglob
dmg_paths=("${OUT_DIR}"/PurePaste-*-arm64.dmg)
shopt -u nullglob
if [[ ${#dmg_paths[@]} -eq 1 ]]; then
  dmg_path="${dmg_paths[0]}"
  run_hdiutil_with_retry hdiutil verify "${dmg_path}"

  mount_dir="$(mktemp -d "${TMPDIR:-/tmp}/purepaste-dmg-verify.XXXXXX")"
  mounted=false
  cleanup() {
    if [[ "${mounted}" == true ]]; then
      hdiutil detach "${mount_dir}" >/dev/null 2>&1 || hdiutil detach -force "${mount_dir}" >/dev/null 2>&1 || true
    fi
    rmdir "${mount_dir}" 2>/dev/null || true
  }
  trap cleanup EXIT

  run_hdiutil_with_retry hdiutil attach -readonly -nobrowse -noautoopen -noverify -mountpoint "${mount_dir}" "${dmg_path}" >/dev/null
  mounted=true

  codesign --verify --deep --strict --verbose=2 "${mount_dir}/PurePaste.app"
  diff -qr "${APP_PATH}" "${mount_dir}/PurePaste.app"
  echo "Verified DMG and PurePaste.app signature (${EXPECTED_AUTHORITY})."
else
  echo "Verified PurePaste.app signature (${EXPECTED_AUTHORITY}); no single DMG found in ${OUT_DIR}."
fi
