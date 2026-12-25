#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="MacPowerMonitor"
DIST_DIR="$PROJECT_ROOT/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
HELPER_BUNDLE="$APP_BUNDLE/Contents/Helpers/MacPowerMonitorDashboard.app"
INFO_PLIST="$PROJECT_ROOT/Resources/Info.plist"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST")"
ARCH="${1:-$(uname -m)}"

DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}-${ARCH}.zip"
DMG_PATH="$DIST_DIR/$DMG_NAME"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
SUMS_PATH="$DIST_DIR/SHA256SUMS.txt"

echo "==> Cleaning stale release archives in $DIST_DIR..."
mkdir -p "$DIST_DIR"
rm -f "$DIST_DIR/${APP_NAME}-"*.dmg "$DIST_DIR/${APP_NAME}-"*.zip "$SUMS_PATH"

echo "==> Step 1/4: Building release app bundle ($APP_NAME v$VERSION, $ARCH)..."
"$SCRIPT_DIR/build_app.sh"

echo "==> Verifying nested helper and outer app bundle signatures..."
codesign --verify --deep --strict "$HELPER_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Step 2/4: Creating drag-to-install DMG ($DMG_NAME)..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

ditto "$APP_BUNDLE" "$STAGE_DIR/$APP_NAME.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH"
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

echo "==> Verifying DMG integrity..."
hdiutil verify "$DMG_PATH"

echo "==> Step 3/4: Creating ZIP archive ($ZIP_NAME)..."
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Step 4/4: Generating and verifying SHA256SUMS.txt..."
(
    cd "$DIST_DIR"
    shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)

echo ""
echo "==> Release packaging complete!"
ls -lh "$APP_BUNDLE" "$DMG_PATH" "$ZIP_PATH" "$SUMS_PATH"
echo ""
cat "$SUMS_PATH"
