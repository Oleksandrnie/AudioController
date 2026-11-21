#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_PNG="$ROOT_DIR/Resources/AppIcon.png"
OUTPUT_ICNS="${1:-$ROOT_DIR/build/AppIcon.icns}"

for tool in sips iconutil; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: missing tool: $tool. Install Xcode or Command Line Tools." >&2
        exit 1
    fi
done
if [[ ! -f "$SOURCE_PNG" ]]; then
    echo "Error: app icon source not found: $SOURCE_PNG" >&2
    exit 1
fi

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/audiocontroller-iconset.XXXXXX")"
ICONSET_DIR="$TEMP_DIR/AppIcon.iconset"
trap 'rm -rf "$ICONSET_DIR"' EXIT
mkdir -p "$ICONSET_DIR"
mkdir -p "$(dirname "$OUTPUT_ICNS")"

for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" "$SOURCE_PNG" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null
    double_size=$((size * 2))
    sips -s format png -z "$double_size" "$double_size" "$SOURCE_PNG" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$ICONSET_DIR" -o "$OUTPUT_ICNS"
echo "Created: $OUTPUT_ICNS"
