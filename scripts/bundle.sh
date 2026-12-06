#!/bin/sh
# Собирает ApolloMixer и мост apollo-mcp и заворачивает в .app.
# Использование: scripts/bundle.sh [debug|release]   (по умолчанию release)
# APP_OUT — куда положить .app (по умолчанию build/ApolloMixer.app). Обновление из приложения
# собирает в build/.staging и само подменяет запущенный бандл.
#
# Подпись (по убыванию приоритета):
#   DEVELOPER_ID="Developer ID Application: Имя (TEAMID)" — hardened runtime + entitlements;
#     вместе с NOTARY_PROFILE (профиль `xcrun notarytool store-credentials`) ещё и нотаризация.
#   SIGNING_IDENTITY — самоподписанный сертификат из scripts/make-signing-cert.sh
#     (по умолчанию «Apollo Mixer Local Signing», берётся, если он есть в связке ключей).
#   Иначе ad-hoc: каждая сборка для macOS — новое приложение, доступ к микрофону спросят снова.
set -eu
CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BUILD_DATE="$(date +%s)"
VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || echo 0.0.0)"
BUILD_NUMBER="$(date -r "$BUILD_DATE" +%Y%m%d%H%M)"

echo "Сборка $CONFIG…"
swift build -c "$CONFIG" --product ApolloMixer
swift build -c "$CONFIG" --product apollo-mcp
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="${APP_OUT:-$ROOT/build/ApolloMixer.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN_DIR/ApolloMixer" "$APP/Contents/MacOS/ApolloMixer"
cp "$BIN_DIR/apollo-mcp" "$APP/Contents/MacOS/apollo-mcp"

# Иконка: Resources/AppIcon/AppIcon-1024.png → AppIcon.icns (исходник рисует make-icon.swift).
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
  <key>ApolloSourceRoot</key><string>$ROOT</string>
  <key>ApolloBuildConfig</key><string>$CONFIG</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Apollo Mixer забирает звук входов Apollo, чтобы обработать его сторонними плагинами и вернуть на VIRTUAL-каналы.</string>
</dict>
</plist>
PLIST

# --- Подпись ---
ENTITLEMENTS="$ROOT/scripts/ApolloMixer.entitlements"
LOCAL_IDENTITY="${SIGNING_IDENTITY:-Apollo Mixer Local Signing}"
DEVELOPER_ID="${DEVELOPER_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ -n "$DEVELOPER_ID" ]; then
    echo "Подпись Developer ID: $DEVELOPER_ID (hardened runtime)"
    codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" \
        "$APP/Contents/MacOS/apollo-mcp"
    codesign --force --timestamp --options runtime --entitlements "$ENTITLEMENTS" \
        --sign "$DEVELOPER_ID" "$APP"
elif security find-identity -p codesigning 2>/dev/null | grep -qF "\"$LOCAL_IDENTITY\""; then
    echo "Подпись локальным сертификатом «$LOCAL_IDENTITY»"
    codesign --force --sign "$LOCAL_IDENTITY" "$APP/Contents/MacOS/apollo-mcp"
    codesign --force --sign "$LOCAL_IDENTITY" "$APP"
else
    echo "Подпись ad-hoc (нет сертификата «$LOCAL_IDENTITY»: scripts/make-signing-cert.sh)"
    codesign --force --sign - "$APP/Contents/MacOS/apollo-mcp"
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"

if [ -n "$DEVELOPER_ID" ] && [ -n "$NOTARY_PROFILE" ]; then
    echo "Нотаризация (профиль $NOTARY_PROFILE)…"
    ZIP="$(dirname "$APP")/ApolloMixer-notarize.zip"
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    rm -f "$ZIP"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
elif [ -n "$NOTARY_PROFILE" ]; then
    echo "NOTARY_PROFILE задан без DEVELOPER_ID — нотаризация пропущена (нужна подпись Developer ID)." >&2
fi
echo "$APP"
