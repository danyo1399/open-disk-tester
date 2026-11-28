#!/bin/bash
# Builds "Open Disk Tester.app" (SwiftUI app + bundled drivetester helper).
#
#   scripts/build-app.sh            # release build into ./build
#   scripts/build-app.sh debug      # debug build
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh
#
# Without SIGN_IDENTITY the bundle is ad-hoc signed, which is enough to run it
# locally (right-click → Open the first time if Gatekeeper complains).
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

IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP/Contents/MacOS/drivetester"
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

echo "Built: $APP"
echo "Command-line tool: $APP/Contents/MacOS/drivetester"
