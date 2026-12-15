#!/usr/bin/env bash
set -euo pipefail

# Packages prebuilt macOS (arm64) + iOS (arm64) libchiaki and all of its static
# C dependencies into a single CChiaki.xcframework.zip + SHA-256 checksum.
#
# Usage:
#   ./scripts/build-chiaki-xcframework.sh            # uses existing ThirdParty builds
#   ./scripts/build-chiaki-xcframework.sh --rebuild  # runs setup-deps.sh --ios first

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
THIRD_PARTY="$ROOT_DIR/ThirdParty"
CHIAKI="$THIRD_PARTY/chiaki-ng"
IOS_DEPS="$THIRD_PARTY/ios-deps/install"
OUT_DIR="$ROOT_DIR/dist"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for arg in "$@"; do
    case "$arg" in
        --rebuild) "$SCRIPT_DIR/setup-deps.sh" --ios ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done

BREW_PREFIX="$(brew --prefix)"
OPENSSL_PREFIX="$(brew --prefix openssl@3)"

mkdir -p "$WORK/macos" "$WORK/ios" "$WORK/headers" "$OUT_DIR"

echo "==> Staging CChiaki headers..."
cp "$ROOT_DIR/Sources/CChiaki/include/cchiaki_umbrella.h" "$WORK/headers/cchiaki_umbrella.h"
cp -R "$CHIAKI/lib/include/chiaki" "$WORK/headers/chiaki"
cp -R "$CHIAKI/build/lib/include/chiaki/." "$WORK/headers/chiaki/"

cat > "$WORK/headers/module.modulemap" << 'EOF'
module CChiaki {
    header "cchiaki_umbrella.h"
    export *
}
EOF

echo "==> Compiling cchiaki_bridge.c for macOS (arm64)..."
xcrun --sdk macosx clang \
    -arch arm64 \
    -mmacosx-version-min=15.0 \
    -O2 -c \
    -I"$WORK/headers" \
    -I"$CHIAKI/third-party/nanopb" \
    "$ROOT_DIR/Sources/CChiaki/cchiaki_bridge.c" \
    -o "$WORK/macos/cchiaki_bridge.o"

echo "==> Merging macOS static libraries into libCChiaki.a..."
libtool -static -o "$WORK/macos/libCChiaki.a" \
    "$WORK/macos/cchiaki_bridge.o" \
    "$CHIAKI/build/lib/libchiaki.a" \
    "$CHIAKI/build/third-party/curl/lib/libcurl.a" \
    "$CHIAKI/build/third-party/libjerasure.a" \
    "$CHIAKI/build/third-party/libgf_complete.a" \
    "$OPENSSL_PREFIX/lib/libssl.a" \
    "$OPENSSL_PREFIX/lib/libcrypto.a" \
    "$BREW_PREFIX/lib/libopus.a" \
    "$BREW_PREFIX/lib/libjson-c.a" \
    "$BREW_PREFIX/lib/libminiupnpc.a" \
    "$BREW_PREFIX/lib/libevent.a" \
    "$BREW_PREFIX/lib/libevent_pthreads.a" \
    "$BREW_PREFIX/lib/libnghttp2.a"

echo "==> Compiling cchiaki_bridge.c for iOS (arm64)..."
xcrun --sdk iphoneos clang \
    -arch arm64 \
    -miphoneos-version-min=18.0 \
    -O2 -c \
    -I"$WORK/headers" \
    -I"$CHIAKI/third-party/nanopb" \
    "$ROOT_DIR/Sources/CChiaki/cchiaki_bridge.c" \
    -o "$WORK/ios/cchiaki_bridge.o"

echo "==> Merging iOS static libraries into libCChiaki.a..."
libtool -static -o "$WORK/ios/libCChiaki.a" \
    "$WORK/ios/cchiaki_bridge.o" \
    "$CHIAKI/build-ios/lib/libchiaki.a" \
    "$CHIAKI/build-ios/third-party/curl/lib/libcurl.a" \
    "$CHIAKI/build-ios/third-party/libjerasure.a" \
    "$CHIAKI/build-ios/third-party/libgf_complete.a" \
    "$CHIAKI/build-ios/_deps/json-c-build/libjson-c.a" \
    "$CHIAKI/build-ios/_deps/miniupnpc-build/libminiupnpc.a" \
    "$IOS_DEPS/lib/libssl.a" \
    "$IOS_DEPS/lib/libcrypto.a" \
    "$IOS_DEPS/lib/libopus.a" \
    "$IOS_DEPS/lib/libevent.a" \
    "$IOS_DEPS/lib/libevent_pthreads.a"

echo "==> Creating CChiaki.xcframework..."
rm -rf "$OUT_DIR/CChiaki.xcframework" "$OUT_DIR/CChiaki.xcframework.zip"
xcodebuild -create-xcframework \
    -library "$WORK/macos/libCChiaki.a" -headers "$WORK/headers" \
    -library "$WORK/ios/libCChiaki.a" -headers "$WORK/headers" \
    -output "$OUT_DIR/CChiaki.xcframework"

echo "==> Zipping CChiaki.xcframework..."
ditto -c -k --sequesterRsrc --keepParent \
    "$OUT_DIR/CChiaki.xcframework" \
    "$OUT_DIR/CChiaki.xcframework.zip"

CHECKSUM="$(shasum -a 256 "$OUT_DIR/CChiaki.xcframework.zip" | awk '{print $1}')"
SIZE="$(du -h "$OUT_DIR/CChiaki.xcframework.zip" | awk '{print $1}')"
echo ""
echo "==> Done!"
echo "    Archive:  $OUT_DIR/CChiaki.xcframework.zip ($SIZE)"
echo "    Checksum: $CHECKSUM"
