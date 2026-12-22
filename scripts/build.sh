#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
BUILD="$ROOT/dist"
SWIFT_CACHE="${AGENTDESK_SWIFT_CACHE:-$BUILD/swift-cache-arm64-macos13}"
mkdir -p "$BUILD"
WORK="$(mktemp -d "$BUILD/.build.XXXXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
APP="$WORK/AgentDesk.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AgentDesk.icns" "$APP/Contents/Resources/AgentDesk.icns"
cp "$ROOT/scripts/report-dot-task.py" "$ROOT/scripts/report-chatgpt-work-task.py" \
   "$ROOT/scripts/report-one-dot-task.py" "$ROOT/scripts/task_event_publisher.py" "$APP/Contents/Resources/"
cp -R "$ROOT/Resources/PixelTrial" "$APP/Contents/Resources/PixelTrial"
mkdir -p "$APP/Contents/Resources/PixelCharacters"
cp "$ROOT/Resources/PixelCharacters/catalog.json" "$APP/Contents/Resources/PixelCharacters/catalog.json"
cp -R "$ROOT/Resources/PixelCharacters/characters" "$APP/Contents/Resources/PixelCharacters/characters"

xcrun --sdk macosx swiftc -O -target arm64-apple-macosx13.0 \
  -module-cache-path "$SWIFT_CACHE" "$ROOT/Sources/AgentDesk/"*.swift \
  -lsqlite3 -o "$APP/Contents/MacOS/AgentDesk"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
rm -rf -- "$BUILD/AgentDesk.app"
mv "$APP" "$BUILD/AgentDesk.app"
printf 'Built: %s\n' "$BUILD/AgentDesk.app"
