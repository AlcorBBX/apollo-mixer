#!/bin/sh
# Builds the loopback HAL driver bundle: Driver/build.sh <output dir> [build number]
# The bundle is installed into /Library/Audio/Plug-Ins/HAL by the app (Settings → Recording devices).
# Its build number is a hash of the source, so the app offers an update only when the driver changed.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:?output directory}"
SRC="$ROOT/Driver/ApolloMixerLoopback"
VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || echo 0.0.0)"
BUILD="${2:-$(cat "$SRC/ApolloMixerLoopback.c" "$SRC/Info.plist" "$ROOT/Sources/CApolloLoopback/include/ApolloLoopback.h" | shasum | cut -c1-12)}"
BUNDLE="$OUT/ApolloMixerLoopback.driver"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra -Werror -Wno-unused-parameter \
    -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -I "$ROOT/Sources/CApolloLoopback/include" \
    -framework CoreAudio -framework CoreFoundation \
    -o "$BUNDLE/Contents/MacOS/ApolloMixerLoopback" "$SRC/ApolloMixerLoopback.c"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" "$SRC/Info.plist" > "$BUNDLE/Contents/Info.plist"
echo "$BUNDLE"
