#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/CastTap.app"
DRIVER_BUNDLE="$BUILD_DIR/CastTap.driver"

# 1. Build & sign the CoreAudio HAL driver
"$ROOT_DIR/Scripts/build-driver.sh"

# 2. Build the release Swift app binary
mkdir -p /tmp/ct-cache /tmp/ct-tmp
CLANG_MODULE_CACHE_PATH=/tmp/ct-cache \
SWIFT_MODULE_CACHE_PATH=/tmp/ct-cache \
TMPDIR=/tmp/ct-tmp \
swift build --disable-sandbox --package-path "$ROOT_DIR" -c release --product CastTap

BIN_PATH="$(CLANG_MODULE_CACHE_PATH=/tmp/ct-cache SWIFT_MODULE_CACHE_PATH=/tmp/ct-cache TMPDIR=/tmp/ct-tmp swift build --disable-sandbox --package-path "$ROOT_DIR" -c release --show-bin-path)/CastTap"

if [ ! -f "$BIN_PATH" ]; then
    echo "Error: Built CastTap binary not found at $BIN_PATH" >&2
    exit 1
fi

# 3. Assemble CastTap.app bundle with embedded CastTap.driver, AppIcon.icns, and libopus
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/CastTap"
cp "$ROOT_DIR/Sources/CastTapApp/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$ROOT_DIR/Sources/CastTapApp/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp -R "$DRIVER_BUNDLE" "$APP_BUNDLE/Contents/Resources/CastTap.driver"

LIBOPUS_SRC=""
for candidate in /opt/homebrew/lib/libopus.0.dylib /usr/local/lib/libopus.0.dylib; do
    if [ -f "$candidate" ]; then
        LIBOPUS_SRC="$candidate"
        break
    fi
done
if [ -n "$LIBOPUS_SRC" ]; then
    cp -L "$LIBOPUS_SRC" "$APP_BUNDLE/Contents/Frameworks/libopus.0.dylib"
    chmod 755 "$APP_BUNDLE/Contents/Frameworks/libopus.0.dylib"
    install_name_tool -id "@rpath/libopus.0.dylib" "$APP_BUNDLE/Contents/Frameworks/libopus.0.dylib" 2>/dev/null || true
    echo "Bundled libopus from $LIBOPUS_SRC"
else
    echo "Warning: libopus.0.dylib not found; app will fall back to runtime search or HTTP streaming" >&2
fi

# 4. Strip extended attributes and ad-hoc sign inside-out
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
if [ -f "$APP_BUNDLE/Contents/Frameworks/libopus.0.dylib" ]; then
    codesign --force --sign - "$APP_BUNDLE/Contents/Frameworks/libopus.0.dylib"
fi
codesign --force --sign - "$APP_BUNDLE/Contents/Resources/CastTap.driver/Contents/MacOS/CastTapDriver"
codesign --force --sign - "$APP_BUNDLE/Contents/Resources/CastTap.driver"
codesign --force --sign - "$APP_BUNDLE/Contents/MacOS/CastTap"
codesign --force --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Built and signed app bundle: $APP_BUNDLE"
