#!/bin/bash
set -euo pipefail

tools_dir="$(cd "$(dirname "$0")" && pwd)"
source_png="$tools_dir/Artwork/AppIcon.png"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir "$iconset"

for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$source_png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size * 2))
  sips -z "$retina" "$retina" "$source_png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$iconset" -o "$work/AppIcon.icns"
install -m 644 "$work/AppIcon.icns" "$tools_dir/../Resources/AppIcon.icns"
