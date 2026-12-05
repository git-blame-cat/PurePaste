#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
MACOS_DIR="${ROOT_DIR}/macos"
OUT_DIR="${ROOT_DIR}/artifacts/macos"
APP_DIR="${OUT_DIR}/PurePaste.app"
ZIP_PATH="${OUT_DIR}/PurePaste-2.0.0-arm64.zip"
DMG_PATH="${OUT_DIR}/PurePaste-2.0.0-arm64.dmg"

rm -rf "${APP_DIR}" "${ZIP_PATH}" "${DMG_PATH}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

swift build --package-path "${MACOS_DIR}" -c release --arch arm64
SWIFT_BIN_DIR="$(swift build --package-path "${MACOS_DIR}" -c release --arch arm64 --show-bin-path)"
cp "${SWIFT_BIN_DIR}/PurePaste" "${APP_DIR}/Contents/MacOS/PurePaste"

# SwiftPM 资源 bundle 必须随可执行文件进入 App Resources，Bundle.module 才能找到 schema.sql。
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

PACKAGED_BUNDLE="${APP_DIR}/Contents/Resources/PurePaste_PurePaste.bundle"
if [[ ! -f "${PACKAGED_BUNDLE}/Contents/Resources/schema.sql" && ! -f "${PACKAGED_BUNDLE}/schema.sql" ]]; then
  echo "Error: 资源复制后仍未找到 PurePaste_PurePaste.bundle/schema.sql。" >&2
  exit 1
fi

# 若后续提供正式 icns，沿用稳定的 App bundle 资源位置。
if [[ -f "${MACOS_DIR}/Resources/PurePaste.icns" ]]; then
  cp "${MACOS_DIR}/Resources/PurePaste.icns" "${APP_DIR}/Contents/Resources/PurePaste.icns"
fi

cat > "${APP_DIR}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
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
  <string>2.0.0</string>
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

codesign --force --deep --sign - "${APP_DIR}"
ditto -c -k --keepParent "${APP_DIR}" "${ZIP_PATH}"

STAGING="${OUT_DIR}/dmg-staging"
rm -rf "${STAGING}"
mkdir -p "${STAGING}"
cp -R "${APP_DIR}" "${STAGING}/PurePaste.app"
ln -s /Applications "${STAGING}/Applications"
if hdiutil create -volname "PurePaste" -srcfolder "${STAGING}" -ov -format UDZO "${DMG_PATH}" 2>/dev/null; then
  echo "Packaged macOS DMG: ${DMG_PATH}"
else
  echo "Notice: hdiutil unavailable in sandbox; PurePaste.app and PurePaste-2.0.0-arm64.zip are ready."
fi
rm -rf "${STAGING}"

shasum -a 256 "${ZIP_PATH}" > "${ZIP_PATH}.sha256"
if [[ -f "${DMG_PATH}" ]]; then
  shasum -a 256 "${DMG_PATH}" > "${DMG_PATH}.sha256"
fi

echo "Packaged macOS App: ${APP_DIR}"
echo "Packaged macOS ZIP: ${ZIP_PATH}"
ls -lh "${APP_DIR}/Contents/MacOS/PurePaste" "${ZIP_PATH}" "${ZIP_PATH}.sha256"
