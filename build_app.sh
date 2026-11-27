#!/bin/bash
set -e

cd "$(dirname "$0")"

echo "Building GTFA..."
swift build -c release 2>&1

# Date-stamped build number, so the running app can say how old it is (see the
# footer in ContentView). A stale copy in /Applications is invisible otherwise —
# that is exactly how a January bundle kept "failing" on links the current
# build fetches fine.
BUILD_STAMP="$(date +%Y.%m.%d.%H%M)"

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
cat > "$APP_DIR/Info.plist" << PLIST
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
    <string>${BUILD_STAMP}</string>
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

# Ad-hoc sign so Gatekeeper stops re-prompting after every rebuild.
codesign --force --deep --sign - "dist/GTFA.app" 2>/dev/null || true

# Install to /Applications. Without this the app you launch from Spotlight is
# whatever old bundle happens to be lying around — a January PyInstaller build
# was still being launched months after the Swift rewrite, which is why fixes
# "didn't work".
INSTALL_DIR="/Applications/GTFA.app"
rm -rf "$INSTALL_DIR"
cp -R "dist/GTFA.app" "$INSTALL_DIR" && echo "Installed: $INSTALL_DIR"

# Retire stale duplicates so Spotlight/LaunchServices can only find the new one.
for stale in "../dist/GTFA.app" "$HOME/Applications/GTFA.app"; do
    if [ -d "$stale" ]; then
        mv "$stale" "${stale%.app}.app.retired-$(date +%Y%m%d%H%M%S)"
        echo "Retired stale bundle: $stale"
    fi
done

echo ""
echo "Build complete ($BUILD_STAMP)! App is at: dist/GTFA.app (installed to /Applications)"
echo "You can double-click it or run: open -a GTFA"
echo "CLI usage: gtfa <doi-or-url> [-o <file-or-dir>] [-q]"
