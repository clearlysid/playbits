#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

CONFIG="${1:-debug}"
VERSION="${VERSION:-1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY:-}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"

if [[ "$CONFIG" == "release" ]]; then
    XCODE_CONFIG="Release"
else
    XCODE_CONFIG="Debug"
fi

# Generate Playbits.xcodeproj from project.yml
SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" PLAYBITS_DEV_TEAM="${PLAYBITS_DEV_TEAM:-}" xcodegen generate

xcodebuild \
    -project Playbits.xcodeproj \
    -scheme Playbits \
    -configuration "$XCODE_CONFIG" \
    -destination 'platform=macOS' \
    -derivedDataPath .build-macos \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    SPARKLE_PUBLIC_ED_KEY="$SPARKLE_PUBLIC_ED_KEY" \
    build

BUILT_APP="$SCRIPT_DIR/.build-macos/Build/Products/$XCODE_CONFIG/Playbits.app"
APP_DIR="$SCRIPT_DIR/Playbits.app"
rm -rf "$APP_DIR"
cp -a "$BUILT_APP" "$APP_DIR"

if [[ -n "$CODESIGN_IDENTITY" ]]; then
    echo "Signing $APP_DIR with Developer ID: $CODESIGN_IDENTITY"
    SIGN_ARGS=(--force --options runtime --timestamp --sign "$CODESIGN_IDENTITY")

    # Sign bundled Homebrew dylibs
    for dylib in "$APP_DIR/Contents/Frameworks"/*.dylib; do
        [[ -e "$dylib" ]] || continue
        codesign "${SIGN_ARGS[@]}" "$dylib"
    done

    # Sign WebRTC.framework
    codesign "${SIGN_ARGS[@]}" "$APP_DIR/Contents/Frameworks/WebRTC.framework"

    # Sign Sparkle.framework inside-out (XPCs, Autoupdate, Updater.app, then framework)
    SPARKLE_FW="$APP_DIR/Contents/Frameworks/Sparkle.framework"
    for xpc in "$SPARKLE_FW/Versions/B/XPCServices"/*.xpc; do
        [[ -e "$xpc" ]] || continue
        codesign "${SIGN_ARGS[@]}" "$xpc"
    done
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Autoupdate"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Updater.app"
    codesign "${SIGN_ARGS[@]}" "$SPARKLE_FW"

    # Sign the app bundle itself
    codesign "${SIGN_ARGS[@]}" "$APP_DIR"
    codesign --verify --deep --strict --verbose=2 "$APP_DIR"
else
    # Ad-hoc codesign so macOS LaunchServices & Gatekeeper treat it cleanly
    codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true
fi

echo "Built $APP_DIR (bundle id: play.bits.dev, version: ${VERSION} (${BUILD_NUMBER}))"
