#!/usr/bin/env bash
# TS-2526: Verify Scripts/package-app.sh + Scripts/sign-local.sh embeds
# KouenSleepHelper + com.vit129.kouen.sleep-helper.plist inside-out and passes strict codesign.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

CONFIG="${1:-debug}"

cleanup() {
  rm -rf "$ROOT/Kouen.app"
}
trap cleanup EXIT

swift build -c "$CONFIG" --product Kouen
swift build -c "$CONFIG" --product KouenDaemon
swift build -c "$CONFIG" --product kouen-cli
swift build -c "$CONFIG" --product kouen-mcp
swift build -c "$CONFIG" --product KouenSleepHelper

"$ROOT/Scripts/package-app.sh" "$CONFIG"

APP="$ROOT/Kouen.app"
test -x "$APP/Contents/MacOS/KouenSleepHelper"
test -f "$APP/Contents/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist"
plutil -lint "$APP/Contents/Library/LaunchDaemons/com.vit129.kouen.sleep-helper.plist"

"$ROOT/Scripts/sign-local.sh" "$APP"
codesign --verify --deep --strict "$APP"
echo "PASS: TS-2526 Kouen.app packaged and strictly signed with KouenSleepHelper ($CONFIG)"
