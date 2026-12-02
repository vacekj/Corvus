#!/bin/bash
# Telegram sticker import needs TDLib (libtdjson: Telegram's client library, Boost license) and rlottie
# (Telegram's Lottie renderer for animated stickers, LGPL-2.1). Both come prebuilt for Apple silicon from
# their PyPI wheels, pinned by checksum, into .build/vendor/lib; build-app.sh copies them into the app.
set -euo pipefail
cd "$(dirname "$0")/.."
VENDOR=.build/vendor
LIB=$VENDOR/lib
mkdir -p "$LIB"
fetch() { # url sha256 file-in-wheel...
    local url=$1 sha=$2; shift 2
    local whl=$VENDOR/$(basename "$url")
    if [ ! -f "$whl" ] || ! echo "$sha  $whl" | shasum -a 256 -c --status; then
        curl -sfL -o "$whl" "$url"
        echo "$sha  $whl" | shasum -a 256 -c --status || { echo "error: checksum of $(basename "$url") does not match" >&2; exit 1; }
    fi
    for f in "$@"; do
        [ -f "$LIB/$(basename "$f")" ] || unzip -qjo "$whl" "$f" -d "$LIB"
    done
}
fetch https://files.pythonhosted.org/packages/2b/c0/ab55041c91d72e1cee3d63243354999f98ff0c2d1e5fb12e858fffaa0b85/tdjson-1.8.71.post1-cp313-cp313-macosx_11_0_arm64.whl \
    e4069edab89f21a3a2c0b0d33eaece5d8755302385ce2d78a96b4fad24b53798 \
    tdjson/.dylibs/libtdjson.1.8.71.dylib tdjson/.dylibs/libssl.1.1.dylib tdjson/.dylibs/libcrypto.1.1.dylib
fetch https://files.pythonhosted.org/packages/a0/c6/84f787fc8516acaf5d256c3934491afeb15a6799e73609169b3ffe40e5df/rlottie_python-1.3.8-cp37-abi3-macosx_11_0_arm64.whl \
    93ce14a420cb4ee1bf149440ae4f65a5e8b5ebcce6102d4467ab7cfa0b2f4f52 \
    rlottie_python/librlottie.0.dylib
