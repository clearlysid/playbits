#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

CONFIG="${1:-debug}"
if [[ "$CONFIG" == "release" ]]; then
    swift build -c release
    BUILD_DIR="$SCRIPT_DIR/.build/release"
else
    swift build
    BUILD_DIR="$SCRIPT_DIR/.build/debug"
fi

APP_DIR="$SCRIPT_DIR/Playbits.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Frameworks"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BUILD_DIR/Playbits" "$APP_DIR/Contents/MacOS/Playbits"
cp -R "$BUILD_DIR/WebRTC.framework" "$APP_DIR/Contents/Frameworks/WebRTC.framework"
cp -R "$BUILD_DIR/Playbits_Playbits.bundle" "$APP_DIR/Contents/Resources/Playbits_Playbits.bundle"
cp "$SCRIPT_DIR/Sources/Playbits/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# Bundle non-system (Homebrew) dylibs so Playbits.app runs on any Apple Silicon Mac
bundle_dylibs() {
    local target="$1"
    local deps dep name dest
    deps="$(otool -L "$target" | tail -n +2 | awk '{print $1}' | grep '^/opt/homebrew/' || true)"
    for dep in $deps; do
        name="$(basename "$dep")"
        dest="$APP_DIR/Contents/Frameworks/$name"
        install_name_tool -change "$dep" "@rpath/$name" "$target"
        if [[ ! -f "$dest" ]]; then
            cp -L "$dep" "$dest"
            chmod 755 "$dest"
            install_name_tool -id "@rpath/$name" "$dest"
            bundle_dylibs "$dest"
        fi
    done
}
bundle_dylibs "$APP_DIR/Contents/MacOS/Playbits"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Playbits</string>
    <key>CFBundleExecutable</key>
    <string>Playbits</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>play.bits.dev</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Playbits</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

# Ad-hoc codesign so macOS LaunchServices & Gatekeeper treat it cleanly
codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true

echo "Built $APP_DIR (bundle id: play.bits.dev)"
