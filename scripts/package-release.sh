#!/bin/bash
# Builds a universal, release-ready Open Disk Tester and packages it into ./dist:
#
#   OpenDiskTester-<version>.dmg          drag-to-Applications disk image
#   OpenDiskTester-<version>-macOS.zip    zipped .app
#   SHA256SUMS.txt
#
#   VERSION=1.0.3 BUILD_NUMBER=57 scripts/package-release.sh
#
# Optional signing / notarization (all must be set to notarize):
#   SIGN_IDENTITY       "Developer ID Application: Name (TEAMID)" in the keychain
#   NOTARY_APPLE_ID     Apple ID e-mail
#   NOTARY_TEAM_ID      Developer team ID
#   NOTARY_PASSWORD     app-specific password for the Apple ID
# Without SIGN_IDENTITY the app is ad-hoc signed and not notarized.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:?set VERSION, e.g. VERSION=1.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
DIST="$ROOT/dist"
APP="$ROOT/build/Open Disk Tester.app"
NAME="OpenDiskTester-$VERSION"

cd "$ROOT"
UNIVERSAL="${UNIVERSAL:-1}" APP_VERSION="$VERSION" APP_BUILD="$BUILD_NUMBER" scripts/build-app.sh release

echo "== Architectures"
for bin in OpenDiskTester drivetester; do
  lipo -info "$APP/Contents/MacOS/$bin"
done
if [[ "${UNIVERSAL:-1}" == "1" ]]; then
  for bin in OpenDiskTester drivetester; do
    archs="$(lipo -archs "$APP/Contents/MacOS/$bin")"
    [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "error: $bin is not universal ($archs)"; exit 1; }
  done
fi
"$APP/Contents/MacOS/drivetester" version

NOTARIZE=0
if [[ -n "${SIGN_IDENTITY:-}" && "${SIGN_IDENTITY}" != "-" && -n "${NOTARY_APPLE_ID:-}" && -n "${NOTARY_TEAM_ID:-}" && -n "${NOTARY_PASSWORD:-}" ]]; then
  NOTARIZE=1
fi

notarize() {
  xcrun notarytool submit "$1" --apple-id "$NOTARY_APPLE_ID" --team-id "$NOTARY_TEAM_ID" \
    --password "$NOTARY_PASSWORD" --wait --timeout 30m
}

rm -rf "$DIST"
mkdir -p "$DIST"

if [[ "$NOTARIZE" == "1" ]]; then
  echo "== Notarizing app"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/notarize.zip"
  notarize "$DIST/notarize.zip"
  rm "$DIST/notarize.zip"
  xcrun stapler staple "$APP"
fi

echo "== Zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/$NAME-macOS.zip"

echo "== Disk image"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Open Disk Tester $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DIST/$NAME.dmg"
rm -rf "$STAGE"

if [[ -n "${SIGN_IDENTITY:-}" && "${SIGN_IDENTITY}" != "-" ]]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DIST/$NAME.dmg"
fi
if [[ "$NOTARIZE" == "1" ]]; then
  echo "== Notarizing disk image"
  notarize "$DIST/$NAME.dmg"
  xcrun stapler staple "$DIST/$NAME.dmg"
fi

# Sanity check: the image mounts and contains a valid, runnable app.
MNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DIST/$NAME.dmg" >/dev/null
codesign --verify --deep --strict "$MNT/Open Disk Tester.app"
"$MNT/Open Disk Tester.app/Contents/MacOS/drivetester" version
hdiutil detach "$MNT" >/dev/null

(cd "$DIST" && shasum -a 256 *.dmg *.zip > SHA256SUMS.txt)
echo "NOTARIZED=$NOTARIZE" > "$DIST/.build-info"
echo "== Packaged $VERSION (build $BUILD_NUMBER, notarized: $NOTARIZE)"
ls -la "$DIST"
cat "$DIST/SHA256SUMS.txt"
