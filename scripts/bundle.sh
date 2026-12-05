#!/bin/sh
# Собирает ApolloMixer и мост apollo-mcp и заворачивает в .app.
# Использование: scripts/bundle.sh [debug|release]   (по умолчанию release)
# APP_OUT — куда положить .app (по умолчанию build/ApolloMixer.app). Обновление из приложения
# собирает в build/.staging и само подменяет запущенный бандл.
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
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.apollomixer.app</string>
  <key>CFBundleName</key><string>Apollo Mixer</string>
  <key>CFBundleDisplayName</key><string>Apollo Mixer</string>
  <key>CFBundleExecutable</key><string>ApolloMixer</string>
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
codesign --force --sign - "$APP/Contents/MacOS/apollo-mcp" >/dev/null 2>&1 || true
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "$APP"
