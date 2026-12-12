#!/bin/bash
# Render the checked-in icon source for either app build.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PNG="$1/icon_1024.png"
ICONSET="$1/AppIcon.iconset"
mkdir -p "$ICONSET"
swift "$SCRIPT_DIR/generate_icon.swift" "$PNG"
for size in 16 32 128 256 512; do
    base="$ICONSET/icon_${size}x${size}"
    sips -z "$size" "$size" "$PNG" --out "$base.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$PNG" --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$2"
