#!/usr/bin/env bash
set -euo pipefail

# 在 GitHub Actions macOS Runner 中导入并信任固定自签证书（用于非交互式 codesign）。
if [[ -z "${MACOS_SIGNING_CERTIFICATE:-}" || -z "${MACOS_SIGNING_CERTIFICATE_PASSWORD:-}" ]]; then
  echo "::error::缺少 MACOS_SIGNING_CERTIFICATE 或 MACOS_SIGNING_CERTIFICATE_PASSWORD Secret。" >&2
  exit 1
fi

EXPECTED_FINGERPRINT="${PUREPASTE_SIGNING_CERT_SHA256:-82:34:49:00:44:4D:46:BA:99:DB:9C:35:AB:1A:F2:16:A8:4A:B7:C6:D6:03:07:30:35:83:20:C4:84:27:25:D7}"
WORK_DIR="${RUNNER_TEMP:-/tmp}"
P12_FILE="${WORK_DIR}/purepaste-release-signing.p12"
PEM_FILE="${WORK_DIR}/purepaste-release-signing.pem"
KEYCHAIN_PATH="${WORK_DIR}/purepaste-build.keychain-db"
KEYCHAIN_PASS="purepaste-ci-temp-keychain"

cleanup() {
  rm -f "${P12_FILE}" "${PEM_FILE}"
}
trap cleanup EXIT

printf '%s' "${MACOS_SIGNING_CERTIFICATE}" | base64 --decode > "${P12_FILE}"

extract_cert() {
  openssl pkcs12 "$@" -in "${P12_FILE}" -clcerts -nokeys \
    -passin env:MACOS_SIGNING_CERTIFICATE_PASSWORD -out "${PEM_FILE}"
}
if openssl pkcs12 -help 2>&1 | grep -Fq -- '-legacy'; then
  extract_cert -legacy || extract_cert
else
  extract_cert
fi

actual_fingerprint="$(openssl x509 -in "${PEM_FILE}" -noout -fingerprint -sha256 | cut -d= -f2)"
if [[ "${actual_fingerprint}" != "${EXPECTED_FINGERPRINT}" ]]; then
  echo "::error::签名证书指纹不匹配（预期 ${EXPECTED_FINGERPRINT}，实际 ${actual_fingerprint}）。" >&2
  exit 1
fi

security delete-keychain "${KEYCHAIN_PATH}" 2>/dev/null || true
security create-keychain -p "${KEYCHAIN_PASS}" "${KEYCHAIN_PATH}"
security set-keychain-settings -lut 21600 "${KEYCHAIN_PATH}"
security unlock-keychain -p "${KEYCHAIN_PASS}" "${KEYCHAIN_PATH}"
security import "${P12_FILE}" -k "${KEYCHAIN_PATH}" -P "${MACOS_SIGNING_CERTIFICATE_PASSWORD}" -A -t cert -f pkcs12
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "${KEYCHAIN_PASS}" "${KEYCHAIN_PATH}"
security list-keychains -d user -s "${KEYCHAIN_PATH}" login.keychain-db
sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "${PEM_FILE}"
security find-identity -v -p codesigning "${KEYCHAIN_PATH}"
