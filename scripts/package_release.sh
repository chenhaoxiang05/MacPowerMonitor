#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="MacPowerMonitor"
DIST_DIR="$PROJECT_ROOT/dist"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
INSTALL_DIR="$STAGE_DIR/install"
APP_BUNDLE="$INSTALL_DIR/$APP_NAME.app"
HELPER_BUNDLE="$APP_BUNDLE/Contents/Helpers/MacPowerMonitorDashboard.app"
INFO_PLIST="$PROJECT_ROOT/Resources/Info.plist"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST")"
ARCH="${1:-$(uname -m)}"
if [[ "$ARCH" != "$(uname -m)" ]]; then
    echo "Requested architecture does not match this native build: $ARCH" >&2
    exit 1
fi

DMG_NAME="${APP_NAME}-${VERSION}-${ARCH}.dmg"
ZIP_NAME="${APP_NAME}-${VERSION}-${ARCH}.zip"
DMG_PATH="$STAGE_DIR/$DMG_NAME"
ZIP_PATH="$STAGE_DIR/$ZIP_NAME"

echo "==> Step 1/4: Building release app bundle ($APP_NAME v$VERSION, $ARCH)..."
"$SCRIPT_DIR/build_app.sh"

echo "==> Verifying nested helper and outer app bundle signatures..."
mkdir -p "$INSTALL_DIR"
ditto --norsrc --noextattr "$DIST_DIR/$APP_NAME.app" "$APP_BUNDLE"
codesign --verify --deep --strict "$HELPER_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Step 2/4: Creating drag-to-install DMG ($DMG_NAME)..."
ln -s /Applications "$INSTALL_DIR/Applications"

hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$INSTALL_DIR" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"

echo "==> Verifying DMG integrity..."
hdiutil verify "$DMG_PATH"

echo "==> Step 3/4: Creating ZIP archive ($ZIP_NAME)..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
ditto -x -k "$ZIP_PATH" "$STAGE_DIR/unzipped"
codesign --verify --deep --strict "$STAGE_DIR/unzipped/$APP_NAME.app"

echo "==> Step 4/4: Generating and verifying SHA256SUMS.txt..."
(
    cd "$STAGE_DIR"
    shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)

# Leave previous releases intact until both archives have been verified.
mv "$DMG_PATH" "$ZIP_PATH" "$STAGE_DIR/SHA256SUMS.txt" "$DIST_DIR/"
echo "==> Release packaging complete!"
cd "$DIST_DIR"
ls -lh "$APP_NAME.app" "$DMG_NAME" "$ZIP_NAME" SHA256SUMS.txt
cat SHA256SUMS.txt
