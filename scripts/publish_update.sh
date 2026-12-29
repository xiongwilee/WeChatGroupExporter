#!/bin/zsh
# Publishes the DMG made by build_app.sh, so installed copies offer it as an update.
#   scripts/publish_update.sh "更新说明第一条" "第二条"          prepare dist/update and upload it
#   PREPARE_ONLY=1 scripts/publish_update.sh "…"               only prepare dist/update
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PAGES_PROJECT="wechat-export-helper"
SITE_URL="https://${PAGES_PROJECT}.pages.dev"
DISPLAY_NAME="微信聊天导出助手"
APP_BUNDLE="$PROJECT_DIR/dist/${DISPLAY_NAME}.app"
OUT="$PROJECT_DIR/dist/update"
SIGN_UPDATE="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update"

[[ $# -gt 0 ]] || { echo "Usage: $0 \"what is new\" [more…]" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP_BUNDLE/Contents/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
BUILD_NUMBER="$(plist CFBundleVersion)"
MIN_SYSTEM="$(plist LSMinimumSystemVersion)"
DMG="$PROJECT_DIR/dist/${DISPLAY_NAME}-${VERSION}-macOS-arm64.dmg"
FILE="WeChatExportHelper-${VERSION}.dmg"

# Never offer something other Macs would refuse to open.
xcrun stapler validate -q "$DMG" || { echo "Error: $DMG is not notarized." >&2; exit 1; }

LIVE_BUILD="$(curl -fsS "$SITE_URL/appcast.xml" 2>/dev/null | sed -n 's:.*<sparkle\:version>\(.*\)</sparkle\:version>.*:\1:p' | head -1 || true)"
if [[ -n "$LIVE_BUILD" ]] && (( BUILD_NUMBER <= LIVE_BUILD )); then
  echo "Error: build $LIVE_BUILD is already published. Raise BUILD_NUMBER in build_app.sh." >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$DMG" "$OUT/$FILE"
SIGNATURE="$("$SIGN_UPDATE" --account wechat-export-helper "$OUT/$FILE")"

NOTES=""
for LINE in "$@"; do
  LINE="${LINE//&/&amp;}"; LINE="${LINE//</&lt;}"; LINE="${LINE//>/&gt;}"
  NOTES+="<li>${LINE}</li>"
done

cat > "$OUT/appcast.xml" << XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>${DISPLAY_NAME}</title>
    <item>
      <title>${VERSION}</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>${BUILD_NUMBER}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MIN_SYSTEM}</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <description><![CDATA[<ul>${NOTES}</ul>]]></description>
      <enclosure url="${SITE_URL}/${FILE}" type="application/octet-stream" ${SIGNATURE}/>
    </item>
  </channel>
</rss>
XML
printf '/ /%s 302\n/latest /%s 302\n' "$FILE" "$FILE" > "$OUT/_redirects"
printf '/appcast.xml\n  Cache-Control: no-cache\n' > "$OUT/_headers"
xmllint --noout "$OUT/appcast.xml"
echo "Prepared $OUT"
[[ "${PREPARE_ONLY:-0}" == "1" ]] && exit 0

npx --yes wrangler pages deploy "$OUT" --project-name "$PAGES_PROJECT" --branch main --commit-dirty=true
echo "Published ${VERSION} (${BUILD_NUMBER}): $SITE_URL/latest"
