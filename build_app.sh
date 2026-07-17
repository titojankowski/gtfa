#!/bin/bash
set -e

cd "$(dirname "$0")"

echo "Building GTFA..."
swift build -c release 2>&1

# Create .app bundle
APP_DIR="dist/GTFA.app/Contents"
rm -rf dist
mkdir -p "$APP_DIR/MacOS"
mkdir -p "$APP_DIR/Resources"

# Copy binary
cp .build/release/GTFA "$APP_DIR/MacOS/GTFA"

# Copy app icon
cp Resources/AppIcon.icns "$APP_DIR/Resources/AppIcon.icns"

# Create Info.plist
cat > "$APP_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>GTFA</string>
    <key>CFBundleDisplayName</key>
    <string>GTFA</string>
    <key>CFBundleIdentifier</key>
    <string>com.gtfa.app</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>GTFA</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

# Expose the CLI (the app binary doubles as `gtfa` when given arguments)
BIN_DIR="/opt/homebrew/bin"
if [ -d "$BIN_DIR" ] && [ -w "$BIN_DIR" ]; then
    ln -sf "$(pwd)/dist/GTFA.app/Contents/MacOS/GTFA" "$BIN_DIR/gtfa"
    echo "CLI installed: $BIN_DIR/gtfa"
fi

echo ""
echo "Build complete! App is at: dist/GTFA.app"
echo "You can double-click it or run: open dist/GTFA.app"
echo "CLI usage: gtfa <doi-or-url> [-o <file-or-dir>] [-q]"
