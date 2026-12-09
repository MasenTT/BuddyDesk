#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
BUILD="$ROOT/dist"
mkdir -p "$BUILD"
WORK="$(mktemp -d "$BUILD/.build.XXXXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
APP="$WORK/BuddyDesk.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/BuddyDesk.icns" "$APP/Contents/Resources/BuddyDesk.icns"
xcrun --sdk macosx swiftc -O -target arm64-apple-macosx13.0 \
  -module-cache-path "$BUILD/swift-cache" "$ROOT/Sources/BuddyDesk/main.swift" \
  -lsqlite3 -o "$APP/Contents/MacOS/BuddyDesk"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
rm -rf -- "$BUILD/BuddyDesk.app"
mv "$APP" "$BUILD/BuddyDesk.app"
printf 'Built: %s\n' "$BUILD/BuddyDesk.app"
