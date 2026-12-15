#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DRIVER_BUNDLE="$BUILD_DIR/CastTap.driver"

rm -rf "$DRIVER_BUNDLE"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"

clang \
    -arch arm64 \
    -bundle \
    -O2 \
    -Wall -Wextra -Werror \
    -fvisibility=hidden \
    -mmacosx-version-min=13.0 \
    -framework CoreAudio \
    -framework CoreFoundation \
    "$ROOT_DIR/Driver/CastTapDriver.c" \
    -o "$DRIVER_BUNDLE/Contents/MacOS/CastTapDriver"

cp "$ROOT_DIR/Driver/Info.plist" "$DRIVER_BUNDLE/Contents/Info.plist"

# Strip extended attributes and ad-hoc sign inside-out for macOS coreaudiod
xattr -cr "$DRIVER_BUNDLE" 2>/dev/null || true
codesign --force --sign - "$DRIVER_BUNDLE/Contents/MacOS/CastTapDriver"
codesign --force --sign - "$DRIVER_BUNDLE"
codesign --verify --deep --strict "$DRIVER_BUNDLE"

echo "Built and signed: $DRIVER_BUNDLE"
