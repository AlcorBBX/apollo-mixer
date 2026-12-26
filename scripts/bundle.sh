#!/bin/sh
# Builds ApolloMixer and the apollo-mcp bridge and wraps them into an .app.
# Usage: scripts/bundle.sh [debug|release]   (release by default)
# APP_OUT — where to put the .app (build/ApolloMixer.app by default). The in-app updater
# builds into build/.staging and swaps the running bundle itself.
# UNIVERSAL=1 — build arm64 + x86_64 (release builds for download); the host architecture otherwise.
# DISTRIBUTION=1 — a build for download: no ApolloSourceRoot, so the source updater stays off.
#
# Signing (in descending priority):
#   DEVELOPER_ID="Developer ID Application: Name (TEAMID)" — hardened runtime + entitlements;
#     together with NOTARY_PROFILE (a `xcrun notarytool store-credentials` profile) it also notarizes.
#   SIGNING_IDENTITY — a self-signed certificate from scripts/make-signing-cert.sh
#     ("Apollo Mixer Local Signing" by default, used if it is in the keychain).
#   Otherwise ad-hoc: for macOS every build is a new app, so microphone access is asked for again.
set -eu
CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BUILD_DATE="$(date +%s)"
VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || echo 0.0.0)"
BUILD_NUMBER="$(date -r "$BUILD_DATE" +%Y%m%d%H%M)"

ARCH_FLAGS=""
[ "${UNIVERSAL:-0}" = 1 ] && ARCH_FLAGS="--arch arm64 --arch x86_64"

echo "Building ${CONFIG}…"
# shellcheck disable=SC2086 # ARCH_FLAGS is a list of flags
swift build -c "$CONFIG" $ARCH_FLAGS --product ApolloMixer
# shellcheck disable=SC2086
swift build -c "$CONFIG" $ARCH_FLAGS --product apollo-mcp
# shellcheck disable=SC2086
BIN_DIR="$(swift build -c "$CONFIG" $ARCH_FLAGS --show-bin-path)"

APP="${APP_OUT:-$ROOT/build/ApolloMixer.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN_DIR/ApolloMixer" "$APP/Contents/MacOS/ApolloMixer"
cp "$BIN_DIR/apollo-mcp" "$APP/Contents/MacOS/apollo-mcp"

# Icon: Resources/AppIcon/AppIcon-1024.png → AppIcon.icns (the source is drawn by make-icon.swift).
ICON_SRC="$ROOT/Resources/AppIcon/AppIcon-1024.png"
mkdir -p "$APP/Contents/Resources"
if [ -f "$ICON_SRC" ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for SIZE in 16 32 128 256 512; do
        sips -z $SIZE $SIZE "$ICON_SRC" --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
        DOUBLE=$((SIZE * 2))
        sips -z $DOUBLE $DOUBLE "$ICON_SRC" --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$(dirname "$ICONSET")"
fi
# Loopback HAL driver (recording devices): the app installs it from here into /Library/Audio/Plug-Ins/HAL.
"$ROOT/Driver/build.sh" "$APP/Contents/Resources" >/dev/null
DRIVER="$APP/Contents/Resources/ApolloMixerLoopback.driver"
# Localizations: Resources/Localization/<lang>.lproj/{Localizable,InfoPlist}.strings → the bundle's Resources.
# English is the base language: the keys in the source are English, so a missing translation falls back to them.
for LPROJ in "$ROOT"/Resources/Localization/*.lproj; do
    [ -d "$LPROJ" ] && cp -R "$LPROJ" "$APP/Contents/Resources/"
done
# Licenses of the vendored plugin API headers (MIT asks for the notice to go with the program).
VENDOR="$ROOT/Sources/CPluginHost/vendor"
mkdir -p "$APP/Contents/Resources/Licenses"
cp "$VENDOR/vst3/pluginterfaces/LICENSE.txt" "$APP/Contents/Resources/Licenses/VST3-SDK.txt"
cp "$VENDOR/clap/LICENSE" "$APP/Contents/Resources/Licenses/CLAP.txt"
# The source root lets the in-app updater rebuild from this checkout; a downloaded build has none.
SOURCE_ROOT_KEY="  <key>ApolloSourceRoot</key><string>$ROOT</string>"
[ "${DISTRIBUTION:-0}" = 1 ] && SOURCE_ROOT_KEY=""
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.apollomixer.app</string>
  <key>CFBundleName</key><string>Apollo Mixer</string>
  <key>CFBundleDisplayName</key><string>Apollo Mixer</string>
  <key>CFBundleExecutable</key><string>ApolloMixer</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>ApolloBuildDate</key><string>$BUILD_DATE</string>
$SOURCE_ROOT_KEY
  <key>ApolloBuildConfig</key><string>$CONFIG</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ru</string></array>
  <key>NSMicrophoneUsageDescription</key><string>Apollo Mixer captures the sound of the Apollo inputs to process it with third-party plugins and return it on the VIRTUAL channels.</string>
</dict>
</plist>
PLIST

# --- Signing ---
ENTITLEMENTS="$ROOT/scripts/ApolloMixer.entitlements"
LOCAL_IDENTITY="${SIGNING_IDENTITY:-Apollo Mixer Local Signing}"
DEVELOPER_ID="${DEVELOPER_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ -n "$DEVELOPER_ID" ]; then
    echo "Signing with Developer ID: $DEVELOPER_ID (hardened runtime)"
    codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" \
        "$APP/Contents/MacOS/apollo-mcp"
    codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" "$DRIVER"
    codesign --force --timestamp --options runtime --entitlements "$ENTITLEMENTS" \
        --sign "$DEVELOPER_ID" "$APP"
elif security find-identity -p codesigning 2>/dev/null | grep -qF "\"$LOCAL_IDENTITY\""; then
    echo "Signing with the local certificate “${LOCAL_IDENTITY}”"
    # One codesign process for all three: if the key still asks for access, it asks once, not per call.
    # Nested code goes first, the app last (its seal covers the already signed nested code).
    codesign --force --sign "$LOCAL_IDENTITY" "$APP/Contents/MacOS/apollo-mcp" "$DRIVER" "$APP"
else
    echo "Signing ad-hoc (no certificate “${LOCAL_IDENTITY}”: scripts/make-signing-cert.sh)"
    codesign --force --sign - "$APP/Contents/MacOS/apollo-mcp"
    codesign --force --sign - "$DRIVER"
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

if [ -n "$DEVELOPER_ID" ] && [ -n "$NOTARY_PROFILE" ]; then
    echo "Notarizing (profile $NOTARY_PROFILE)…"
    ZIP="$(dirname "$APP")/ApolloMixer-notarize.zip"
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    rm -f "$ZIP"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
elif [ -n "$NOTARY_PROFILE" ]; then
    echo "NOTARY_PROFILE is set without DEVELOPER_ID — notarization skipped (a Developer ID signature is required)." >&2
fi
echo "$APP"
