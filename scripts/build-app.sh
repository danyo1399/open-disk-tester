#!/bin/bash
# Builds "Open Disk Tester.app" (SwiftUI app + bundled drivetester helper).
#
#   scripts/build-app.sh            # release build into ./build
#   scripts/build-app.sh debug      # debug build
#
# Environment:
#   UNIVERSAL=1          build for arm64 + x86_64
#   APP_VERSION=1.2.3    stamped into CFBundleShortVersionString
#   APP_BUILD=42         stamped into CFBundleVersion
#   SIGN_IDENTITY="Developer ID Application: …"   (default: ad-hoc signing)
#
# Ad-hoc signing is enough to run the app locally (right-click → Open the
# first time if Gatekeeper complains).
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build"
APP="$OUT/Open Disk Tester.app"

cd "$ROOT"
ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product OpenDiskTester
swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --product drivetester
BIN="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/OpenDiskTester" "$APP/Contents/MacOS/OpenDiskTester"
cp "$BIN/drivetester" "$APP/Contents/MacOS/drivetester"
cp "$ROOT/Sources/OpenDiskTester/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

PLIST="$APP/Contents/Info.plist"
if [[ -n "${APP_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$PLIST"
fi
if [[ -n "${APP_BUILD:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$PLIST"
fi

IDENTITY="${SIGN_IDENTITY:--}"
if [[ "$IDENTITY" == "-" ]]; then
  TIMESTAMP=(--timestamp=none)
else
  TIMESTAMP=(--timestamp)   # required for notarization
fi
codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" "$APP/Contents/MacOS/drivetester"
codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "Built: $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST"))"
echo "Command-line tool: $APP/Contents/MacOS/drivetester"
