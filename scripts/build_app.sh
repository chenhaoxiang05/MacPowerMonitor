#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="MacPowerMonitor"
HELPER_NAME="MacPowerMonitorDashboard"
DIST_DIR="$PROJECT_ROOT/dist"

# File providers can attach FinderInfo as soon as a .app appears in a
# synced checkout. Assemble and verify both signatures outside the checkout.
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
APP_BUNDLE="$STAGE_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
HELPERS_DIR="$CONTENTS_DIR/Helpers"

HELPER_BUNDLE="$HELPERS_DIR/$HELPER_NAME.app"
HELPER_CONTENTS_DIR="$HELPER_BUNDLE/Contents"
HELPER_MACOS_DIR="$HELPER_CONTENTS_DIR/MacOS"
HELPER_RESOURCES_DIR="$HELPER_CONTENTS_DIR/Resources"

echo "==> Building $APP_NAME (agent) & $HELPER_NAME (dashboard) (release)..."
cd "$PROJECT_ROOT"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
AGENT_EXEC="$BIN_DIR/$APP_NAME"
DASHBOARD_EXEC="$BIN_DIR/$HELPER_NAME"

if [[ ! -x "$AGENT_EXEC" ]]; then
    echo "Error: Agent release executable not found at $AGENT_EXEC" >&2
    exit 1
fi
if [[ ! -x "$DASHBOARD_EXEC" ]]; then
    echo "Error: Dashboard release executable not found at $DASHBOARD_EXEC" >&2
    exit 1
fi

echo "==> Auditing Agent dynamic linkage (must have ZERO SwiftUI/Charts/Metal/CoreSVG frameworks)..."
if otool -L "$AGENT_EXEC" | grep -E "SwiftUI\.framework|Charts\.framework|Metal\.framework|CoreSVG\.framework|libswiftSwiftUI|libswiftCharts"; then
    echo "Error: Agent binary unexpectedly linked forbidden UI/Graphics frameworks!" >&2
    exit 1
fi

echo "==> Assembling two-process app bundle at $APP_BUNDLE..."
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$HELPER_MACOS_DIR" "$HELPER_RESOURCES_DIR"

# Outer pure-AppKit Menu Bar Resident Agent
cp "$AGENT_EXEC" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$PROJECT_ROOT/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

# Nested on-demand SwiftUI Dashboard Helper
cp "$DASHBOARD_EXEC" "$HELPER_MACOS_DIR/$HELPER_NAME"
chmod +x "$HELPER_MACOS_DIR/$HELPER_NAME"
cp "$PROJECT_ROOT/Resources/DashboardInfo.plist" "$HELPER_CONTENTS_DIR/Info.plist"
printf 'APPL????' > "$HELPER_CONTENTS_DIR/PkgInfo"

echo "==> Generating AppIcon.icns..."
ICON_TMP_DIR="$STAGE_DIR"
ICONSET_DIR="$ICON_TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

cat > "$ICON_TMP_DIR/generate_icon.swift" << 'SWIFT_EOF'
import AppKit
import CoreGraphics
import Foundation

func renderIcon(pixelSize: Int, to url: URL) throws {
    let size = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "IconGen", code: 1)
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = size * 0.06
    let cardRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = cardRect.width * 0.225
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    let bgColors = [
        CGColor(red: 0.06, green: 0.11, blue: 0.22, alpha: 1.0),
        CGColor(red: 0.09, green: 0.18, blue: 0.36, alpha: 1.0),
        CGColor(red: 0.04, green: 0.08, blue: 0.16, alpha: 1.0)
    ] as CFArray
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: cardRect.minX, y: cardRect.maxY),
            end: CGPoint(x: cardRect.maxX, y: cardRect.minY),
            options: []
        )
    }

    let glowCenter = CGPoint(x: size * 0.5, y: size * 0.52)
    let glowColors = [
        CGColor(red: 0.16, green: 0.65, blue: 1.0, alpha: 0.42),
        CGColor(red: 0.08, green: 0.42, blue: 0.95, alpha: 0.16),
        CGColor(red: 0.05, green: 0.20, blue: 0.55, alpha: 0.0)
    ] as CFArray
    if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 0.45, 1.0]) {
        ctx.drawRadialGradient(
            glowGradient,
            startCenter: glowCenter,
            startRadius: 0,
            endCenter: glowCenter,
            endRadius: size * 0.44,
            options: []
        )
    }

    let ringCenter = CGPoint(x: size * 0.5, y: size * 0.5)
    let ringRadius = size * 0.33
    ctx.setLineWidth(max(1.5, size * 0.032))
    ctx.setLineCap(.round)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.12))
    ctx.addArc(
        center: ringCenter,
        radius: ringRadius,
        startAngle: -.pi * 0.15,
        endAngle: .pi * 1.15,
        clockwise: false
    )
    ctx.strokePath()

    ctx.setStrokeColor(CGColor(red: 0.25, green: 0.78, blue: 1.0, alpha: 0.85))
    ctx.addArc(
        center: ringCenter,
        radius: ringRadius,
        startAngle: .pi * 0.25,
        endAngle: .pi * 1.15,
        clockwise: false
    )
    ctx.strokePath()

    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: size * 0.54, y: size * 0.77))
    bolt.addLine(to: CGPoint(x: size * 0.34, y: size * 0.49))
    bolt.addLine(to: CGPoint(x: size * 0.49, y: size * 0.49))
    bolt.addLine(to: CGPoint(x: size * 0.45, y: size * 0.23))
    bolt.addLine(to: CGPoint(x: size * 0.67, y: size * 0.53))
    bolt.addLine(to: CGPoint(x: size * 0.52, y: size * 0.53))
    bolt.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.015),
        blur: size * 0.06,
        color: CGColor(red: 0.22, green: 0.76, blue: 1.0, alpha: 0.65)
    )
    ctx.addPath(bolt)
    ctx.clip()
    let boltColors = [
        CGColor(red: 0.80, green: 0.96, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.26, green: 0.75, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.14, green: 0.50, blue: 1.0, alpha: 1.0)
    ] as CFArray
    if let boltGradient = CGGradient(colorsSpace: colorSpace, colors: boltColors, locations: [0.0, 0.5, 1.0]) {
        ctx.drawLinearGradient(
            boltGradient,
            start: CGPoint(x: size * 0.5, y: size * 0.78),
            end: CGPoint(x: size * 0.5, y: size * 0.22),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.restoreGState()
    ctx.addPath(cardPath)
    ctx.setLineWidth(max(1.0, size * 0.012))
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18))
    ctx.strokePath()

    guard let image = ctx.makeImage() else {
        throw NSError(domain: "IconGen", code: 2)
    }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 3)
    }
    try pngData.write(to: url)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let entries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in entries {
    try renderIcon(pixelSize: px, to: outputDir.appendingPathComponent(filename))
}
SWIFT_EOF

swift "$ICON_TMP_DIR/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
cp "$RESOURCES_DIR/AppIcon.icns" "$HELPER_RESOURCES_DIR/AppIcon.icns"

echo "==> Ad-hoc signing nested helper first, then outer $APP_BUNDLE..."
xattr -cr "$APP_BUNDLE"
codesign --force --sign - "$HELPER_BUNDLE"
codesign --force --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$HELPER_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

# Swap on the destination volume only after a successful build. The old
# bundle remains available if the copy or signature check fails.
mkdir -p "$DIST_DIR"
INCOMING="$(mktemp -d "$DIST_DIR/.incoming.XXXXXX")"
trap 'rm -rf "$STAGE_DIR" "$INCOMING"' EXIT
ditto --norsrc --noextattr "$APP_BUNDLE" "$INCOMING/$APP_NAME.app"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
codesign --verify --deep "$INCOMING/$APP_NAME.app"
if [[ -e "$APP_BUNDLE" ]]; then
    swift - "$INCOMING/$APP_NAME.app" "$APP_BUNDLE" <<'SWIFT_EOF'
import Darwin
let args = CommandLine.arguments
if renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) != 0 {
    perror("Replacing application bundle")
    exit(1)
}
SWIFT_EOF
else
    mv "$INCOMING/$APP_NAME.app" "$APP_BUNDLE"
fi

BINARY_SIZE="$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
echo "==> Done! Built $APP_BUNDLE ($BINARY_SIZE)"
