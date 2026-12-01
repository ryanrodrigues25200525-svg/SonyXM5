#!/bin/bash
# Builds Driver/build/SonyXM5Spatial.driver (Core Audio HAL 7.1 virtual surround driver).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="build/SonyXM5Spatial.driver"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"

clang -O2 -Wall -Wextra -Werror \
    -bundle \
    -mmacosx-version-min=14.0 \
    -framework CoreAudio \
    -framework CoreFoundation \
    -framework Accelerate \
    -o "$OUT/Contents/MacOS/SonyXM5Spatial" \
    Driver/SonyXM5Spatial.c

cp Driver/Info.plist "$OUT/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$OUT" >/dev/null 2>&1 || true
echo "$OUT"
