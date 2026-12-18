#!/bin/bash
# Render scripts/generate_icon.swift into a macOS .icns bundle (e.g. v2/resources/AppIcon.icns).
# Usage: scripts/build_icon.sh <work_dir> <output.icns>
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: $0 <work_dir> <output.icns>"
    exit 0
fi
if [[ "$#" -ne 2 || -z "$1" || -z "$2" ]]; then
    echo "Usage: $0 <work_dir> <output.icns>" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="$1"
OUT_ICNS="$2"
PNG="$WORK_DIR/icon_1024.png"
ICONSET="$WORK_DIR/AppIcon.iconset"

cleanup() {
    rm -rf "$PNG" "$ICONSET"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rm -rf "$PNG" "$ICONSET"
mkdir -p "$ICONSET" "$(dirname "$OUT_ICNS")"
swift "$SCRIPT_DIR/generate_icon.swift" "$PNG"
for size in 16 32 128 256 512; do
    base="$ICONSET/icon_${size}x${size}"
    sips -z "$size" "$size" "$PNG" --out "$base.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$PNG" --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$OUT_ICNS"
