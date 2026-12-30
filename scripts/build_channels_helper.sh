#!/bin/zsh
# Builds the Channels helper from a fixed, reviewed version of wx_channels_download.
# Usage: scripts/build_channels_helper.sh [--test]     Result: .build/channels-helper/ChannelsHelper
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
COMMIT="6a1e5483bdbea84035f9d19210d5e69fd1d9e94e"
WORK="$PROJECT_DIR/.build/channels-helper"
UPSTREAM="$WORK/upstream-$COMMIT"
MODULE="$WORK/module"
command -v go >/dev/null || { echo "Error: Go is needed to build the Channels helper (brew install go)" >&2; exit 1; }

if [[ ! -f "$UPSTREAM/.ready" ]]; then
  rm -rf "$UPSTREAM"
  mkdir -p "$UPSTREAM"
  git -C "$UPSTREAM" init -q
  git -C "$UPSTREAM" fetch -q --depth 1 https://github.com/ltaoo/wx_channels_download.git "$COMMIT"
  git -C "$UPSTREAM" checkout -q FETCH_HEAD
  touch "$UPSTREAM/.ready"
fi

rm -rf "$MODULE"
mkdir -p "$MODULE"
cp "$PROJECT_DIR"/ChannelsHelper/{*.go,go.mod,go.sum} "$MODULE/"
ln -s "$UPSTREAM" "$WORK/upstream.new" && mv -fh "$WORK/upstream.new" "$WORK/upstream"
cd "$MODULE"
go mod vendor
# The proxy library does not check the server's certificate for web sockets.
chmod u+w vendor/github.com/ltaoo/echo/websocket.go
sed -i '' 's/InsecureSkipVerify: true/InsecureSkipVerify: false/' vendor/github.com/ltaoo/echo/websocket.go
# WeCom may have page processes of the same name; only the personal WeChat's use this cache.
CACHE_CHECK=vendor/wx_channel/pkg/scraper/wxchannels/liteapp_darwin.go
chmod u+w "$CACHE_CHECK"
sed -i '' 's#"pgrep", "-x", "WeChat|WeChatAppEx.\*"#"pgrep", "-f", `WeChat\\.app/Contents/MacOS/WeChat( |$)|(WeChat\\.app/Contents/|com\\.tencent\\.xinWeChat/).*WeChatAppEx`#' "$CACHE_CHECK"
/usr/bin/grep -q '"pgrep", "-f"' "$CACHE_CHECK" || { echo "Error: WeChat process check not adjusted" >&2; exit 1; }
if /usr/bin/grep -rq "InsecureSkipVerify: true" vendor/github.com/ltaoo/echo; then echo "Error: certificate checks are off" >&2; exit 1; fi

if [[ "${1:-}" == "--test" ]]; then go test -mod=vendor -tags embed_inject .; fi
MACOSX_DEPLOYMENT_TARGET=14.0 GOARCH=arm64 go build -mod=vendor -trimpath -tags embed_inject -ldflags "-s -w" -o "$WORK/ChannelsHelper" .
cp "$UPSTREAM/LICENSE" "$WORK/LICENSE-wx_channels_download.txt"
