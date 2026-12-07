#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS_DIR="${ROOT_DIR}/macos"
OUT_DIR="${ROOT_DIR}/artifacts/macos"
APP_DIR="${OUT_DIR}/PurePaste.app"
DEFAULT_VERSION="$(tr -d '[:space:]' < "${ROOT_DIR}/VERSION")"
VERSION="${PUREPASTE_VERSION:-${DEFAULT_VERSION}}"
BUILD_CONFIG="${PUREPASTE_BUILD_CONFIG:-release}"
FAST_LOCAL="${PUREPASTE_FAST:-0}"
if [[ "${FAST_LOCAL}" == "1" && -z "${PUREPASTE_BUILD_CONFIG:-}" ]]; then
  BUILD_CONFIG="debug"
fi
ZIP_PATH="${OUT_DIR}/PurePaste-${VERSION}-arm64.zip"
DMG_PATH="${OUT_DIR}/PurePaste-${VERSION}-arm64.dmg"
SIGNING_IDENTITY="${PUREPASTE_SIGNING_IDENTITY:-Mac Development: PurePaste Self-Signed}"

rm -rf "${APP_DIR}" "${OUT_DIR}"/PurePaste-*-arm64.zip "${OUT_DIR}"/PurePaste-*-arm64.dmg "${OUT_DIR}"/PurePaste-*-arm64.*.sha256
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

# 同步权威 spec/schema.sql 到 macOS 资源目录（内容未变不刷时间戳，避免触发增量构建失效）
SCHEMA_DST="${MACOS_DIR}/Sources/PurePaste/Storage/schema.sql"
if ! cmp -s "${ROOT_DIR}/spec/schema.sql" "${SCHEMA_DST}" 2>/dev/null; then
  cp "${ROOT_DIR}/spec/schema.sql" "${SCHEMA_DST}"
fi

swift build --package-path "${MACOS_DIR}" -c "${BUILD_CONFIG}" --arch arm64
SWIFT_BIN_DIR="$(swift build --package-path "${MACOS_DIR}" -c "${BUILD_CONFIG}" --arch arm64 --show-bin-path)"
cp "${SWIFT_BIN_DIR}/PurePaste" "${APP_DIR}/Contents/MacOS/PurePaste"

shopt -s nullglob
resource_bundles=("${SWIFT_BIN_DIR}"/*.bundle)
shopt -u nullglob
if [[ ${#resource_bundles[@]} -eq 0 ]]; then
  echo "Error: SwiftPM 构建目录中没有资源 bundle，拒绝生成缺少 schema.sql 的应用包。" >&2
  exit 1
fi

EXPECTED_RESOURCE_BUNDLE="${SWIFT_BIN_DIR}/PurePaste_PurePaste.bundle"
if [[ ! -d "${EXPECTED_RESOURCE_BUNDLE}" || ( ! -f "${EXPECTED_RESOURCE_BUNDLE}/Contents/Resources/schema.sql" && ! -f "${EXPECTED_RESOURCE_BUNDLE}/schema.sql" ) ]]; then
  echo "Error: 缺少 PurePaste_PurePaste.bundle 或其中的 schema.sql。" >&2
  exit 1
fi

for resource_bundle in "${resource_bundles[@]}"; do
  cp -R "${resource_bundle}" "${APP_DIR}/Contents/Resources/"
done

for asset in PurePaste.icns tray-mac.png copy.mp3; do
  if [[ -f "${MACOS_DIR}/Resources/${asset}" ]]; then
    cp "${MACOS_DIR}/Resources/${asset}" "${APP_DIR}/Contents/Resources/${asset}"
  fi
done

cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>PurePaste</string>
  <key>CFBundleIconFile</key>
  <string>PurePaste</string>
  <key>CFBundleIdentifier</key>
  <string>com.purepaste.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>PurePaste</string>
  <key>CFBundleDisplayName</key>
  <string>PurePaste</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>PurePaste 需要访问本地网络以在局域网内发现同空间设备并高速直传大文件。</string>
  <key>NSCameraUsageDescription</key>
  <string>PurePaste 需要使用摄像头扫描您主动打开的跨设备配对二维码。</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_purepaste._tcp</string>
  </array>
</dict>
</plist>
PLIST

if ! security find-identity -p codesigning | grep -Fq "${SIGNING_IDENTITY}"; then
  echo "Error: 未在钥匙串找到固定代码签名证书 '${SIGNING_IDENTITY}'，拒绝回退到 ad-hoc 签名。" >&2
  exit 1
fi

codesign --force --deep --sign "${SIGNING_IDENTITY}" "${APP_DIR}"

if [[ "${FAST_LOCAL}" == "1" ]]; then
  codesign --verify --deep --strict --verbose=2 "${APP_DIR}"
  echo "Fast packaged macOS App (${BUILD_CONFIG}): ${APP_DIR}"
  ls -lh "${APP_DIR}/Contents/MacOS/PurePaste"
  exit 0
fi

ditto -c -k --keepParent "${APP_DIR}" "${ZIP_PATH}"

STAGING="${OUT_DIR}/dmg-staging"
rm -rf "${STAGING}"
mkdir -p "${STAGING}"
cp -R "${APP_DIR}" "${STAGING}/PurePaste.app"
ln -s /Applications "${STAGING}/Applications"
dmg_created=false
for attempt in 1 2 3 4 5; do
  rm -f "${DMG_PATH}"
  if hdiutil create -volname "PurePaste" -srcfolder "${STAGING}" -ov -format UDZO "${DMG_PATH}"; then
    dmg_created=true
    break
  fi
  if [[ "${attempt}" -lt 5 ]]; then
    echo "Notice: hdiutil create 第 ${attempt} 次失败，2 秒后重试..." >&2
    sleep 2
  fi
done
if [[ "${dmg_created}" == true ]]; then
  echo "Packaged macOS DMG: ${DMG_PATH}"
else
  echo "Notice: hdiutil unavailable; PurePaste.app and ${ZIP_PATH} are ready." >&2
fi
rm -rf "${STAGING}"

bash "${MACOS_DIR}/scripts/verify_macos_bundle.sh" "${OUT_DIR}"

shasum -a 256 "${ZIP_PATH}" > "${ZIP_PATH}.sha256"
if [[ -f "${DMG_PATH}" ]]; then
  shasum -a 256 "${DMG_PATH}" > "${DMG_PATH}.sha256"
fi

echo "Packaged macOS App: ${APP_DIR}"
echo "Packaged macOS ZIP: ${ZIP_PATH}"
ls -lh "${APP_DIR}/Contents/MacOS/PurePaste" "${ZIP_PATH}" "${ZIP_PATH}.sha256"
