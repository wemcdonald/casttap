#!/usr/bin/env bash
set -euo pipefail

DRIVER_DST="/Library/Audio/Plug-Ins/HAL/CastTap.driver"

if [ -d "$DRIVER_DST" ]; then
    echo "Removing $DRIVER_DST (requires administrator privileges)..."
    sudo rm -rf "$DRIVER_DST"
    sudo killall -9 coreaudiod || true
    echo "CastTap.driver removed and coreaudiod restarted."
else
    echo "CastTap.driver is not installed."
fi
