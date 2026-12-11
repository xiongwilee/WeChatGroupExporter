#!/bin/zsh
set -euo pipefail
# Let cleanup globs such as GroupTrace-*.dmg expand to nothing when no old artifacts exist.
setopt NULL_GLOB

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SWIFT_TARGET="WeChatGroupExporter"
EXEC_NAME="WeChatExportHelper"
DISPLAY_NAME="微信聊天导出助手"
VERSION="1.0.0"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/${DISPLAY_NAME}.app"
PKG_PATH="$DIST_DIR/${DISPLAY_NAME}-${VERSION}-macOS-arm64.pkg"
DMG_PATH="$DIST_DIR/${DISPLAY_NAME}-${VERSION}-macOS-arm64.dmg"

echo "[1/5] Building release binary with SwiftPM..."
cd "$PROJECT_DIR"
SWIFT_FLAGS=()
if ! swift build -c release 2>/dev/null; then
  SWIFT_FLAGS=(--disable-sandbox)
  swift build -c release "${SWIFT_FLAGS[@]}"
fi

BIN_PATH="$(swift build -c release "${SWIFT_FLAGS[@]}" --show-bin-path)/$SWIFT_TARGET"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: release binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "[2/5] Assembling macOS .app bundle at $APP_BUNDLE..."
rm -rf "$DIST_DIR/GroupTrace.app" "$DIST_DIR"/GroupTrace-*.dmg "$DIST_DIR"/GroupTrace-*.pkg "$DIST_DIR/WeChatGroupExporter.app" "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$EXEC_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$EXEC_NAME"

if [[ -f "$PROJECT_DIR/Assets/AppIcon.icns" ]]; then
  echo "      Embedding Assets/AppIcon.icns -> Contents/Resources/AppIcon.icns"
  cp "$PROJECT_DIR/Assets/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

for ZSTD_LIB in \
  /opt/homebrew/opt/zstd/lib/libzstd.1.dylib \
  /opt/homebrew/lib/libzstd.1.dylib \
  /usr/local/opt/zstd/lib/libzstd.1.dylib; do
  if [[ -f "$ZSTD_LIB" ]]; then
    echo "      Embedding $ZSTD_LIB -> Contents/Frameworks/libzstd.1.dylib"
    cp "$ZSTD_LIB" "$APP_BUNDLE/Contents/Frameworks/libzstd.1.dylib"
    chmod 644 "$APP_BUNDLE/Contents/Frameworks/libzstd.1.dylib"
    break
  fi
done

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${EXEC_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.wechat-export-helper</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "[3/5] Ad-hoc signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "[4/5] Packaging macOS .pkg installer at $PKG_PATH..."
rm -f "$PKG_PATH"
pkgbuild \
  --component "$APP_BUNDLE" \
  --install-location /Applications \
  "$PKG_PATH"

if [[ "${SKIP_DMG:-0}" != "1" ]]; then
  echo "[5/5] Packaging macOS .dmg installer at $DMG_PATH..."
  DMG_STAGE="$(mktemp -d /tmp/WeChatExportHelperDMG.XXXXXX)"
  trap 'rm -rf "$DMG_STAGE"' EXIT
  cp -R "$APP_BUNDLE" "$DMG_STAGE/"
  ln -s /Applications "$DMG_STAGE/Applications"
  rm -f "$DMG_PATH"
  hdiutil create \
    -volname "${DISPLAY_NAME}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    "$DMG_PATH"
fi

echo "Done! Release artifacts in $DIST_DIR"
