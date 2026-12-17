#!/usr/bin/env bash
set -euo pipefail

# Installs Homebrew build dependencies and compiles libchiaki (chiaki-ng) for macOS.
# Pass --ios to also cross-compile Opus, libevent, OpenSSL 3, and libchiaki for iOS/iPadOS (arm64).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
THIRD_PARTY="$ROOT_DIR/ThirdParty"
BUILD_IOS=0

for arg in "$@"; do
    case "$arg" in
        --ios) BUILD_IOS=1 ;;
        *) echo "Unknown argument: $arg"; exit 1 ;;
    esac
done

echo "==> Checking Homebrew dependencies..."
brew install xcodegen cmake ninja pkgconf openssl@3 opus protobuf nanopb json-c miniupnpc libevent nghttp2

mkdir -p "$THIRD_PARTY"
if [ ! -d "$THIRD_PARTY/chiaki-ng" ]; then
    echo "==> Cloning chiaki-ng..."
    git clone --depth 1 --recurse-submodules --shallow-submodules \
        https://github.com/streetpea/chiaki-ng.git "$THIRD_PARTY/chiaki-ng"
fi

if [ ! -f "$THIRD_PARTY/chiaki-ng/lib/src/remote/turn_proxy.c" ] && [ -f "$SCRIPT_DIR/patches/chiaki-ng-turn-relay.patch" ]; then
    echo "==> Applying Playbits TURN relay patch to chiaki-ng..."
    git -C "$THIRD_PARTY/chiaki-ng" apply "$SCRIPT_DIR/patches/chiaki-ng-turn-relay.patch"
fi

echo "==> Building macOS arm64 (15.0+) static dependencies..."
DEPS_SRC="$THIRD_PARTY/ios-deps/src"
MACOS_INSTALL="$THIRD_PARTY/macos-deps/install"
mkdir -p "$DEPS_SRC" "$MACOS_INSTALL"

# 1. Opus (macOS 15.0)
if [ ! -d "$DEPS_SRC/opus" ]; then
    git clone --depth 1 --branch v1.5.2 https://github.com/xiph/opus.git "$DEPS_SRC/opus"
fi
cmake -S "$DEPS_SRC/opus" -B "$DEPS_SRC/opus/build-macos" -G Ninja \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_INSTALL_PREFIX="$MACOS_INSTALL" -DBUILD_SHARED_LIBS=OFF \
    -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF
cmake --build "$DEPS_SRC/opus/build-macos"
cmake --install "$DEPS_SRC/opus/build-macos"

# 2. libevent (macOS 15.0 — disable EVENT__HAVE_PIPE2 so macOS 27 SDK doesn't link _pipe2)
if [ ! -d "$DEPS_SRC/libevent" ]; then
    git clone --depth 1 --branch release-2.1.12-stable https://github.com/libevent/libevent.git "$DEPS_SRC/libevent"
fi
rm -rf "$DEPS_SRC/libevent/build-macos"
MACOSX_DEPLOYMENT_TARGET=15.0 cmake -S "$DEPS_SRC/libevent" -B "$DEPS_SRC/libevent/build-macos" -G Ninja \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_C_FLAGS="-mmacosx-version-min=15.0" \
    -DEVENT__HAVE_PIPE2=OFF -DEVENT__HAVE_ACCEPT4=OFF \
    -DCMAKE_INSTALL_PREFIX="$MACOS_INSTALL" -DEVENT__LIBRARY_TYPE=STATIC \
    -DEVENT__DISABLE_OPENSSL=ON -DEVENT__DISABLE_BENCHMARK=ON \
    -DEVENT__DISABLE_TESTS=ON -DEVENT__DISABLE_REGRESS=ON -DEVENT__DISABLE_SAMPLES=ON
cmake --build "$DEPS_SRC/libevent/build-macos"
cmake --install "$DEPS_SRC/libevent/build-macos"

# 3. OpenSSL 3.4 (macOS 15.0)
if [ ! -d "$DEPS_SRC/openssl-3.4.1" ]; then
    curl -sL https://github.com/openssl/openssl/releases/download/openssl-3.4.1/openssl-3.4.1.tar.gz | tar xz -C "$DEPS_SRC"
fi
if [ ! -f "$MACOS_INSTALL/lib/libssl.a" ]; then
    (
        cd "$DEPS_SRC/openssl-3.4.1"
        make distclean >/dev/null 2>&1 || true
        ./Configure darwin64-arm64-cc no-shared no-tests no-ui-console -mmacosx-version-min=15.0 --prefix="$MACOS_INSTALL"
        make -j"$(sysctl -n hw.ncpu)" build_libs
        make install_dev
    )
fi

echo "==> Building libchiaki for macOS (arm64, deployment target 15.0)..."
cd "$THIRD_PARTY/chiaki-ng"
rm -rf build
MACOSX_DEPLOYMENT_TARGET=15.0 cmake -S . -B build -G Ninja \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_C_FLAGS="-mmacosx-version-min=15.0" \
    -DCMAKE_CXX_FLAGS="-mmacosx-version-min=15.0" \
    -DCMAKE_PREFIX_PATH="$MACOS_INSTALL" \
    -DPKG_CONFIG_EXECUTABLE=OFF \
    -DOPENSSL_ROOT_DIR="$MACOS_INSTALL" -DOPENSSL_INCLUDE_DIR="$MACOS_INSTALL/include" \
    -DOPENSSL_SSL_LIBRARY="$MACOS_INSTALL/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$MACOS_INSTALL/lib/libcrypto.a" \
    -DLIBEVENT_INCLUDE_DIRS="$MACOS_INSTALL/include" \
    -DLIBEVENT_LIBRARIES="$MACOS_INSTALL/lib/libevent.a;$MACOS_INSTALL/lib/libevent_pthreads.a" \
    -DOpus_INCLUDE_DIRS="$MACOS_INSTALL/include/opus" -DOpus_LIBRARIES="$MACOS_INSTALL/lib/libopus.a" \
    -DCHIAKI_ENABLE_GUI=OFF -DCHIAKI_ENABLE_CLI=OFF -DCHIAKI_ENABLE_TESTS=OFF \
    -DCHIAKI_ENABLE_FFMPEG_DECODER=OFF -DCHIAKI_ENABLE_PI_DECODER=OFF \
    -DCHIAKI_ENABLE_SPEEX=OFF -DCHIAKI_ENABLE_SETSU=OFF \
    -DCHIAKI_ENABLE_STEAMDECK_NATIVE=OFF -DCHIAKI_ENABLE_STEAM_SHORTCUT=OFF \
    -DCHIAKI_ENABLE_RUDP=ON -DCHIAKI_LIB_ENABLE_OPUS=ON -DCHIAKI_LIB_ENABLE_MBEDTLS=OFF \
    -DCHIAKI_LIB_JSONC_EXTERNAL_PROJECT=ON -DCHIAKI_LIB_MINIUPNPC_EXTERNAL_PROJECT=ON \
    -DCURL_USE_OPENSSL=ON -DCURL_USE_MBEDTLS=OFF -DCURL_USE_SECTRANSP=OFF \
    -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DENABLE_ARES=OFF
NANOPB_GEN="$(brew --prefix)/bin/nanopb_generator.py"
if [ -f "$NANOPB_GEN" ]; then
    sed -i '' "s|$THIRD_PARTY/chiaki-ng/third-party/nanopb/generator/nanopb_generator.py|$NANOPB_GEN|g" build/build.ninja
fi
cmake --build build --target chiaki-lib

if [ "$BUILD_IOS" -eq 1 ]; then
    echo "==> Cross-compiling iOS arm64 dependencies..."
    IOS_SRC="$THIRD_PARTY/ios-deps/src"
    IOS_INSTALL="$THIRD_PARTY/ios-deps/install"
    mkdir -p "$IOS_SRC" "$IOS_INSTALL"

    # 1. Opus
    if [ ! -d "$IOS_SRC/opus" ]; then
        git clone --depth 1 --branch v1.5.2 https://github.com/xiph/opus.git "$IOS_SRC/opus"
    fi
    cmake -S "$IOS_SRC/opus" -B "$IOS_SRC/opus/build-ios" -G Ninja \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
        -DCMAKE_INSTALL_PREFIX="$IOS_INSTALL" -DBUILD_SHARED_LIBS=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_TESTING=OFF
    cmake --build "$IOS_SRC/opus/build-ios"
    cmake --install "$IOS_SRC/opus/build-ios"

    # 2. libevent (disable EVENT__HAVE_PIPE2 so iOS 27 SDK doesn't link _pipe2)
    if [ ! -d "$IOS_SRC/libevent" ]; then
        git clone --depth 1 --branch release-2.1.12-stable https://github.com/libevent/libevent.git "$IOS_SRC/libevent"
    fi
    rm -rf "$IOS_SRC/libevent/build-ios"
    cmake -S "$IOS_SRC/libevent" -B "$IOS_SRC/libevent/build-ios" -G Ninja \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
        -DEVENT__HAVE_PIPE2=OFF -DEVENT__HAVE_ACCEPT4=OFF \
        -DCMAKE_INSTALL_PREFIX="$IOS_INSTALL" -DEVENT__LIBRARY_TYPE=STATIC \
        -DEVENT__DISABLE_OPENSSL=ON -DEVENT__DISABLE_BENCHMARK=ON \
        -DEVENT__DISABLE_TESTS=ON -DEVENT__DISABLE_REGRESS=ON -DEVENT__DISABLE_SAMPLES=ON
    cmake --build "$IOS_SRC/libevent/build-ios"
    cmake --install "$IOS_SRC/libevent/build-ios"

    # 3. OpenSSL 3.4
    if [ ! -d "$IOS_SRC/openssl-3.4.1" ]; then
        curl -sL https://github.com/openssl/openssl/releases/download/openssl-3.4.1/openssl-3.4.1.tar.gz | tar xz -C "$IOS_SRC"
    fi
    (
        cd "$IOS_SRC/openssl-3.4.1"
        export CROSS_TOP="$(xcode-select -p)/Platforms/iPhoneOS.platform/Developer"
        export CROSS_SDK="iPhoneOS.sdk"
        export CC="$(xcrun --sdk iphoneos -f clang)"
        ./Configure ios64-cross no-shared no-tests no-ui-console -miphoneos-version-min=18.0 --prefix="$IOS_INSTALL"
        make -j"$(sysctl -n hw.ncpu)" build_libs
        make install_dev
    )

    # 4. libchiaki for iOS arm64
    cd "$THIRD_PARTY/chiaki-ng"
    sed -i '' 's/^if(APPLE)$/if(APPLE AND NOT IOS)/' CMakeLists.txt
    rm -rf build-ios
    cmake -S . -B build-ios -G Ninja \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
        -DCMAKE_FIND_ROOT_PATH="$IOS_INSTALL" -DCMAKE_PREFIX_PATH="$IOS_INSTALL" \
        -DPKG_CONFIG_EXECUTABLE=OFF \
        -DOPENSSL_ROOT_DIR="$IOS_INSTALL" -DOPENSSL_INCLUDE_DIR="$IOS_INSTALL/include" \
        -DOPENSSL_SSL_LIBRARY="$IOS_INSTALL/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$IOS_INSTALL/lib/libcrypto.a" \
        -DLIBEVENT_INCLUDE_DIRS="$IOS_INSTALL/include" \
        -DLIBEVENT_LIBRARIES="$IOS_INSTALL/lib/libevent.a;$IOS_INSTALL/lib/libevent_pthreads.a" \
        -DOpus_INCLUDE_DIRS="$IOS_INSTALL/include/opus" -DOpus_LIBRARIES="$IOS_INSTALL/lib/libopus.a" \
        -DCHIAKI_ENABLE_TESTS=OFF -DCHIAKI_ENABLE_CLI=OFF -DCHIAKI_ENABLE_GUI=OFF \
        -DCHIAKI_ENABLE_FFMPEG_DECODER=OFF -DCHIAKI_ENABLE_PI_DECODER=OFF \
        -DCHIAKI_ENABLE_SPEEX=OFF -DCHIAKI_ENABLE_SETSU=OFF \
        -DCHIAKI_ENABLE_STEAMDECK_NATIVE=OFF -DCHIAKI_ENABLE_STEAM_SHORTCUT=OFF \
        -DCHIAKI_ENABLE_RUDP=ON -DCHIAKI_LIB_ENABLE_OPUS=ON -DCHIAKI_LIB_ENABLE_MBEDTLS=OFF \
        -DCHIAKI_LIB_JSONC_EXTERNAL_PROJECT=ON -DCHIAKI_LIB_MINIUPNPC_EXTERNAL_PROJECT=ON \
        -DCURL_USE_OPENSSL=ON -DCURL_USE_MBEDTLS=OFF -DCURL_USE_SECTRANSP=OFF \
        -DUSE_LIBIDN2=OFF -DUSE_NGHTTP2=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DENABLE_ARES=OFF
    NANOPB_GEN="$(brew --prefix)/bin/nanopb_generator.py"
    if [ -f "$NANOPB_GEN" ]; then
        sed -i '' "s|$THIRD_PARTY/chiaki-ng/third-party/nanopb/generator/nanopb_generator.py|$NANOPB_GEN|g" build-ios/build.ninja
    fi
    cmake --build build-ios --target chiaki-lib
fi

echo "==> Done!"
