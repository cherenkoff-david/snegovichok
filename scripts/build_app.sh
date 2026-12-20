#!/bin/bash
# Собирает Snegovichok.app и DMG-образ для установки.
# Использование: ./scripts/build_app.sh [debug|release]

set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT/build"
APP_NAME="Снеговичок"
BUNDLE_ID="ru.snegovichok.app"
EXECUTABLE="Snegovichok"
VERSION="0.2.0"

cd "$ROOT"

echo "==> Сборка ($CONFIG)"
swift build -c "$CONFIG"

BIN_DIR="$ROOT/.build/arm64-apple-macosx/$CONFIG"
[ -d "$BIN_DIR" ] || BIN_DIR="$ROOT/.build/$CONFIG"

if [ ! -x "$BIN_DIR/$EXECUTABLE" ]; then
    echo "Не найден бинарник в $BIN_DIR" >&2
    exit 1
fi

# Компилируем metallib в ресурсный бандл.
RES_BUNDLE="$BIN_DIR/Snegovichok_SnowEngine.bundle"
if [ -f "$RES_BUNDLE/Shaders.metal" ]; then
    echo "==> Компиляция Metal-шейдеров"
    xcrun -sdk macosx metal -c "$RES_BUNDLE/Shaders.metal" -o "$RES_BUNDLE/Shaders.air"
    xcrun -sdk macosx metallib "$RES_BUNDLE/Shaders.air" -o "$RES_BUNDLE/Shaders.metallib"
fi

APP="$BUILD_DIR/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> Сборка бандла $APP"
cp "$BIN_DIR/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [ -d "$RES_BUNDLE" ]; then
    cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"
fi

# Иконка, если есть.
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || true
fi

# Удаляем карантин с нашей сборки и подписываемся ad-hoc.
echo "==> Подпись (ad-hoc)"
codesign --force --deep --sign - "$APP" 2>/dev/null || echo "  (подпись пропущена)"

echo "==> DMG"
DMG="$BUILD_DIR/Snegovichok-$VERSION.dmg"
rm -f "$DMG"
STAGE="$BUILD_DIR/dmg-stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

echo ""
echo "Готово:"
echo "  *.app: $APP"
echo "  *.dmg: $DMG"
