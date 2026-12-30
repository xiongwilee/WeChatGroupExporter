#!/bin/zsh
set -euo pipefail
# Let cleanup globs such as GroupTrace-*.dmg expand to nothing when no old artifacts exist.
setopt NULL_GLOB

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SWIFT_TARGET="WeChatGroupExporter"
EXEC_NAME="WeChatExportHelper"
DISPLAY_NAME="微信聊天助手"
# Raise both for every release: people see VERSION, the updater compares BUILD_NUMBER.
VERSION="1.4.0"
BUILD_NUMBER="10"
# Where installed copies look for updates, and the public half of the key that signs them.
# The private half is in the login keychain (Sparkle account "wechat-export-helper").
UPDATE_FEED_URL="https://wechat-export-helper.pages.dev/appcast.xml"
UPDATE_PUBLIC_KEY="RWjh+NmqW91TPuw7OXz+1vKdD6WZYZllaSfOTtvm/nw="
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
rm -rf "$DIST_DIR/GroupTrace.app" "$DIST_DIR"/GroupTrace-*.dmg "$DIST_DIR"/GroupTrace-*.pkg "$DIST_DIR/WeChatGroupExporter.app" "$DIST_DIR/微信聊天导出助手.app" "$APP_BUNDLE"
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

echo "      Embedding the Channels helper"
"$PROJECT_DIR/scripts/build_channels_helper.sh" --test
mkdir -p "$APP_BUNDLE/Contents/Helpers"
cp "$PROJECT_DIR/.build/channels-helper/ChannelsHelper" "$APP_BUNDLE/Contents/Helpers/"
cp "$PROJECT_DIR/.build/channels-helper/LICENSE-wx_channels_download.txt" "$APP_BUNDLE/Contents/Resources/"

echo "      Embedding Sparkle.framework (updates)"
SPARKLE="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
cp -R "$SPARKLE" "$APP_BUNDLE/Contents/Frameworks/"
SPARKLE="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
# Only sandboxed apps need the XPC services.
rm -rf "$SPARKLE/XPCServices" "$SPARKLE/Versions/B/XPCServices"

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
    <string>${BUILD_NUMBER}</string>
    <key>SUFeedURL</key>
    <string>${UPDATE_FEED_URL}</string>
    <key>SUPublicEDKey</key>
    <string>${UPDATE_PUBLIC_KEY}</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUVerifyUpdateBeforeExtraction</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# Signing: a "Developer ID Application" certificate plus Apple notarization is what lets the app
# open on other Macs without the "Apple cannot verify…" warning. Without one we fall back to ad-hoc.
#   SIGN_IDENTITY   certificate to sign with (default: the first "Developer ID Application" in the keychain)
#   NOTARY_PROFILE  notarytool keychain profile (default: WeChatExportHelper), created once with
#                   xcrun notarytool store-credentials
SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
INSTALLER_IDENTITY="${INSTALLER_IDENTITY:-$(security find-identity -v | awk -F'"' '/Developer ID Installer/ {print $2; exit}')}"
NOTARY_PROFILE="${NOTARY_PROFILE:-WeChatExportHelper}"

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "[3/5] Signing with \"$SIGN_IDENTITY\" (hardened runtime, secure timestamp)..."
  # Sign nested code first, then the app itself.
  for LIB in "$APP_BUNDLE"/Contents/Frameworks/*.dylib "$APP_BUNDLE/Contents/Helpers/ChannelsHelper" "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE"; do
    codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$LIB"
  done
  codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
  codesign --verify --strict --deep --verbose=2 "$APP_BUNDLE"
else
  echo "[3/5] No Developer ID Application certificate found: ad-hoc signing only."
  echo "      Other Macs will show \"Apple cannot verify…\" when opening this build."
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "[4/5] Packaging macOS .pkg installer at $PKG_PATH..."
rm -f "$PKG_PATH"
if [[ -n "$INSTALLER_IDENTITY" ]]; then
  pkgbuild --component "$APP_BUNDLE" --install-location /Applications \
    --sign "$INSTALLER_IDENTITY" --timestamp "$PKG_PATH"
else
  echo "      No Developer ID Installer certificate: skipping the .pkg (an unsigned .pkg is always blocked)."
  echo "      Distribute the .dmg instead."
fi

NOTARIZED=0
notarize() {
  local target="$1"
  if [[ -z "$SIGN_IDENTITY" ]]; then return; fi
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "      Notary profile \"$NOTARY_PROFILE\" not found: skipping notarization of $(basename "$target")."
    echo "      Create it once with: xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --key <AuthKey.p8> --key-id <KEY_ID> --issuer <ISSUER_ID>"
    return
  fi
  echo "      Submitting $(basename "$target") to Apple notary service (usually a few minutes)..."
  xcrun notarytool submit "$target" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$target"
  NOTARIZED=1
}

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
  if [[ -n "$SIGN_IDENTITY" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
  fi
  notarize "$DMG_PATH"
  # The DMG's ticket also covers the app inside it; staple the loose app and pkg too when possible.
  if [[ "$NOTARIZED" == "1" ]]; then xcrun stapler staple "$APP_BUNDLE" || true; fi
fi
if [[ -f "$PKG_PATH" && -n "$INSTALLER_IDENTITY" ]]; then notarize "$PKG_PATH"; fi

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Gatekeeper check:"
  spctl --assess --type execute --verbose=2 "$APP_BUNDLE" 2>&1 || true
  [[ -f "$DMG_PATH" ]] && { spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_PATH" 2>&1 || true; }
fi

echo "Done! Release artifacts in $DIST_DIR"
