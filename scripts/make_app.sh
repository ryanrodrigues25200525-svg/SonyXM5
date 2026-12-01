#!/bin/bash
# Builds SonyXM5.app (menu-bar extra) from the SwiftPM executable.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
swift build -c "$CONFIG" --product SonyXM5
./scripts/build_driver.sh

APP=build/SonyXM5.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/$CONFIG/SonyXM5" "$APP/Contents/MacOS/SonyXM5"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R ".build/$CONFIG/SonyXM5_SonyXM5.bundle" "$APP/Contents/Resources/"
cp -R "build/SonyXM5Spatial.driver" "$APP/Contents/Resources/SonyXM5Spatial.driver"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Sony XM5</string>
    <key>CFBundleDisplayName</key>
    <string>Sony XM5</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleExecutable</key>
    <string>SonyXM5</string>
    <key>CFBundleIdentifier</key>
    <string>com.ryanrodrigues.sonyxm5</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Connects to your Sony headphones over Bluetooth to read and change their settings.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Captures system audio so it can be rendered through a spatial audio mix on your XM5.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Reads the 7.1 virtual loopback audio stream so Sony XM5 can render true 3D spatial audio to your headphones.</string>
    <key>NSSupportsAutomaticTermination</key>
    <false/>
    <key>NSSupportsSuddenTermination</key>
    <false/>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$APP" >/dev/null 2>&1 || true
echo "$APP"