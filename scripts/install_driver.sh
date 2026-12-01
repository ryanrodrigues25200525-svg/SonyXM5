#!/bin/bash
# Builds and installs SonyXM5Spatial.driver into /Library/Audio/Plug-Ins/HAL/ and restarts coreaudiod.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build_driver.sh

DEST="/Library/Audio/Plug-Ins/HAL/SonyXM5Spatial.driver"
echo "Installing $DEST (requires administrator privileges)..."
sudo rsync -a --delete "build/SonyXM5Spatial.driver/" "$DEST/"
sudo chown -R root:wheel "$DEST"
sudo killall coreaudiod || true
echo "Installed SonyXM5Spatial.driver and restarted coreaudiod."
