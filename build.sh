#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/cache
export SWIFT_MODULECACHE_PATH="$PWD/build/cache"
export CLANG_MODULE_CACHE_PATH="$SWIFT_MODULECACHE_PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
export TMPDIR="$PWD/build/"
product='DiffData Write.app'
# Only the installed app should appear in Launch Services or Privacy & Security.
stage="$(mktemp -d "$PWD/build/.product.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
out="$stage/$product"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp Info.plist "$out/Contents/Info.plist"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$SWIFT_MODULECACHE_PATH" -O -whole-module-optimization -parse-as-library Sources/*.swift -o "$out/Contents/MacOS/DiffDataWrite"
# Release builders can supply a stable Apple signing identity. Never select a key automatically.
identity="${DIFFDATA_SIGNING_IDENTITY:--}"
if [[ -d build/audio-engine ]]; then
    ./setup-audio --check
    mkdir -p "$out/Contents/Helpers"
    cp build/audio-engine/whisper-cli "$out/Contents/Helpers/"
    cp build/audio-engine/{ggml-base.en.bin,Whisper-LICENSE.txt} "$out/Contents/Resources/"
    /usr/bin/codesign --force --sign "$identity" --identifier org.diffdata.write.whisper --timestamp=none "$out/Contents/Helpers/whisper-cli"
fi
/usr/bin/codesign --force --sign "$identity" --identifier org.diffdata.write --timestamp=none "$out"
/usr/bin/codesign --verify --deep --strict "$out"
(cd "$stage" && /usr/bin/zip -Xqr DiffDataWrite.zip "$product" -x '*/.DS_Store')
mv "$stage/DiffDataWrite.zip" "$PWD/build/DiffDataWrite.zip"
echo "Built $PWD/build/DiffDataWrite.zip"
