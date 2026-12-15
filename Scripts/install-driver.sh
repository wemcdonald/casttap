#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DRIVER_SRC="${1:-$ROOT_DIR/build/CastTap.driver}"
HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DRIVER_DST="$HAL_DIR/CastTap.driver"
LEGACY_DST="$HAL_DIR/CastBridge.driver"

if [ ! -d "$DRIVER_SRC" ]; then
    echo "Error: Driver bundle not found at $DRIVER_SRC. Run Scripts/build-driver.sh first." >&2
    exit 1
fi

echo "Installing CastTap.driver to $HAL_DIR (requires administrator privileges)..."
sudo rm -rf "$LEGACY_DST" "$DRIVER_DST"
sudo cp -R "$DRIVER_SRC" "$DRIVER_DST"
sudo chown -R root:wheel "$DRIVER_DST"
sudo chmod -R 755 "$DRIVER_DST"
sudo killall -9 coreaudiod || true

echo "CastTap.driver installed and coreaudiod restarted."
