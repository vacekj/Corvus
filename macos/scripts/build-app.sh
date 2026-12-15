#!/bin/sh
# Builds "Corvus.app" into macos/build/.
#   1. the Rust library: the Signal backend, the history key wrapping and SQLCipher (../signal-backend, corvus-core)
#   2. the voice call tunnel (signal-call-tunnel)
#   3. the Swift package (release)
#   4. the app bundle: executable, backend, resources, Info.plist, icon, ad-hoc signature
set -eu

cd "$(dirname "$0")/.."
MACOS_DIR=$(pwd)
REPO_DIR=$(cd .. && pwd)

# The SwiftUI macros ship with Xcode, not with the Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

VERSION=$(sed -n 's/^project(corvus VERSION \([0-9.]*\).*/\1/p' "$REPO_DIR/CMakeLists.txt")
VERSION=${VERSION:-0.0.0}
# The commit is compared with the release tags ("build-<sha>") by the app's update check.
COMMIT=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || true)

# Code signature: CORVUS_SIGN_IDENTITY, else the first "Developer ID Application" identity in the
# keychain, else ad hoc. With an ad-hoc signature every build is a "new" app for the keychain, so macOS
# asks again for the history key; a stable identity keeps "Always Allow" across rebuilds.
# CORVUS_SIGN_IDENTITY=- forces an ad-hoc signature.
if [ -z "${CORVUS_SIGN_IDENTITY:-}" ]; then
    CORVUS_SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
fi
SIGN_ID=${CORVUS_SIGN_IDENTITY:--}
echo "Signing with: $SIGN_ID"

BACKEND_MANIFEST="$REPO_DIR/signal-backend/Cargo.toml"
if [ ! -f "$BACKEND_MANIFEST" ]; then
    echo "error: $BACKEND_MANIFEST not found." >&2
    echo "       Corvus needs its Signal backend from signal-backend/ to build the app." >&2
    exit 1
fi

echo "==> Building the Rust library (Signal backend, history key wrapping, SQLCipher)"
# The C and C++ parts (BoringSSL, SQLCipher, …) for the app's minimum macOS, like the Swift code: built for
# the SDK's version instead, they may call functions older systems do not have. Through the compiler flags,
# not MACOSX_DEPLOYMENT_TARGET: that also applies to the proc-macro libraries, which the macOS 27 linker
# then writes so that rustc cannot load them ("mis-aligned LINKEDIT string pool").
export CFLAGS="${CFLAGS:-} -mmacosx-version-min=14.0" CXXFLAGS="${CXXFLAGS:-} -mmacosx-version-min=14.0"
# One static library, linked into the app by the Swift package (Package.swift).
cargo build --release --locked --manifest-path "$BACKEND_MANIFEST" -p corvus-core
CORE_LIB="${CARGO_TARGET_DIR:-$REPO_DIR/signal-backend/target}/release/libcorvus_core.a"
if [ ! -f "$CORE_LIB" ]; then
    echo "error: $CORE_LIB was not built." >&2
    exit 1
fi

echo "==> Building signal-call-tunnel (voice calls)"
# Its own workspace (RingRTC + Signal's prebuilt, checksum-pinned WebRTC); see call-tunnel/scripts/build.sh.
TUNNEL_TARGET="${CARGO_TARGET_DIR:-$REPO_DIR/signal-backend/target}/call-tunnel"
TUNNEL_BIN=$(CARGO_TARGET_DIR="$TUNNEL_TARGET" "$REPO_DIR/signal-backend/call-tunnel/scripts/build.sh" | tail -1)

echo "==> Building Swift package"
# File-by-file release builds (Package.swift) need SwiftPM's native build system: the Swift Build engine,
# the default since Swift 6.4, plans a whole-module compile and a clean build then stops at "unable to open
# dependencies file … CorvusCore-primary.d". Without the native one the whole module is optimized at once.
BUILD_SYSTEM=""
if [ -z "${CI:-}" ] && [ "${CORVUS_WMO:-}" != "1" ]; then
    if swift build --help 2>/dev/null | grep -q 'native .*Native Build System'; then
        BUILD_SYSTEM="--build-system native"
    elif swift build --help 2>/dev/null | grep -q -- '--build-system'; then
        export CORVUS_WMO=1
    fi
fi
# shellcheck disable=SC2086
swift build -c release $BUILD_SYSTEM --package-path "$MACOS_DIR"
# shellcheck disable=SC2086
BIN=$(swift build -c release $BUILD_SYSTEM --package-path "$MACOS_DIR" --show-bin-path 2>/dev/null)

APP="$MACOS_DIR/build/Corvus.app"
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN/corvus" "$APP/Contents/MacOS/"
# MCP server / CLI through which AI agents read the chats the user allows (Settings → Agents).
cp "$BIN/corvus-agent" "$APP/Contents/MacOS/"
# TDLib's process for Telegram sticker packs (Sources/CorvusTelegram).
cp "$BIN/corvus-telegram" "$APP/Contents/MacOS/"
# Whisper speech recognition for transcripts of voice messages (Sources/CorvusWhisper).
cp "$BIN/corvus-whisper" "$APP/Contents/MacOS/"
# The backend (inside the app's executable) starts one tunnel per call from the executable's directory.
cp "$TUNNEL_BIN" "$APP/Contents/MacOS/signal-call-tunnel"
# SwiftPM resource bundle (sound) and the emoji data shared with the Qt app.
cp -R "$BIN/CorvusMac_CorvusMac.bundle" "$APP/Contents/Resources/"
cp "$REPO_DIR/resources/emoji-catalog.json" "$REPO_DIR/resources/emoji-names.json" "$REPO_DIR/resources/emoji-keywords.json" "$APP/Contents/Resources/"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@COMMIT@/$COMMIT/g" "$MACOS_DIR/Support/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Icon from the shared SVG (Quick Look renders SVG; sips/iconutil build the .icns).
ICONSET=$(mktemp -d)/AppIcon.iconset
mkdir -p "$ICONSET"
if qlmanage -t -s 1024 -o "$(dirname "$ICONSET")" "$REPO_DIR/packaging/corvus.svg" >/dev/null 2>&1; then
    SRC="$(dirname "$ICONSET")/corvus.svg.png"
    for size in 16 32 128 256 512; do
        sips -z $size $size "$SRC" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
        sips -z $((size * 2)) $((size * 2)) "$SRC" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" || echo "warning: icon could not be created"
else
    echo "warning: icon could not be rendered, the app uses the generic icon"
fi

# Signal Desktop history import (tools/signal-desktop-import).
echo "==> Building Signal Desktop import helper"
cargo build --release --locked --manifest-path "$REPO_DIR/tools/signal-desktop-import/Cargo.toml"
cp "$REPO_DIR/tools/signal-desktop-import/target/release/corvus-signal-import" "$APP/Contents/Helpers/"
codesign --force --sign "$SIGN_ID" --timestamp=none "$APP/Contents/Helpers/corvus-signal-import"

# Telegram sticker import: TDLib and rlottie (scripts/fetch-telegram-libs.sh), loaded when needed.
echo "==> Telegram libraries"
"$MACOS_DIR/scripts/fetch-telegram-libs.sh"
mkdir -p "$APP/Contents/Frameworks"
for lib in libtdjson.1.8.71.dylib libssl.1.1.dylib libcrypto.1.1.dylib librlottie.0.dylib; do
    cp "$MACOS_DIR/.build/vendor/lib/$lib" "$APP/Contents/Frameworks/"
    chmod u+w "$APP/Contents/Frameworks/$lib"
    install_name_tool -id "@rpath/$lib" "$APP/Contents/Frameworks/$lib" 2>/dev/null
    codesign --force --sign "$SIGN_ID" --timestamp=none "$APP/Contents/Frameworks/$lib"
done

echo "==> Signing ($SIGN_ID)"
codesign --force --options runtime --sign "$SIGN_ID" --timestamp=none "$APP/Contents/MacOS/signal-call-tunnel"
codesign --force --options runtime --sign "$SIGN_ID" --timestamp=none --identifier io.github.corvus.agent "$APP/Contents/MacOS/corvus-agent"
codesign --force --sign "$SIGN_ID" --timestamp=none --identifier io.github.corvus.telegram "$APP/Contents/MacOS/corvus-telegram"
codesign --force --sign "$SIGN_ID" --timestamp=none --identifier io.github.corvus.whisper "$APP/Contents/MacOS/corvus-whisper"
codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"

echo "Done: $APP"
