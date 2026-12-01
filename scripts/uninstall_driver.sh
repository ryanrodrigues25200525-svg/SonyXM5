#!/bin/bash
# Removes SonyXM5Spatial.driver from /Library/Audio/Plug-Ins/HAL/ and restarts coreaudiod.
set -euo pipefail

DEST="/Library/Audio/Plug-Ins/HAL/SonyXM5Spatial.driver"
if [ -d "$DEST" ]; then
    sudo rm -rf "$DEST"
    sudo killall coreaudiod || true
    echo "Removed $DEST and restarted coreaudiod."
else
    echo "$DEST is not installed."
fi
