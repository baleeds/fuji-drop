#!/bin/sh
# Renders the app icon SVGs (and the connect screen's mark) into the asset catalog.  Usage: tools/icon/render.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../Apps/Lightsmith/Assets.xcassets/AppIcon.appiconset"
tmp=$(mktemp -d)
python3 "$here/icon.py" "$tmp"
# The night artwork in light and dark mode (the catalog has no separate dark image), and the tinted one.
for m in night tinted; do
  rsvg-convert -w 1024 -h 1024 "$tmp/icon-$m.svg" -o "$tmp/$m.png"
  # App icons must be opaque RGB (no alpha channel).
  magick "$tmp/$m.png" -background black -alpha remove -alpha off "PNG24:$out/icon-$m.png"
done
rsvg-convert -w 600 -h 600 "$tmp/icon-mark.svg" -o "$here/../../Apps/Lightsmith/Assets.xcassets/LightsmithMark.imageset/mark.png"
# The Mac app's icon: the night artwork at every size its asset catalog lists, opaque like the iPhone's.
mac="$here/../../Apps/LightsmithMac/Assets.xcassets/AppIcon.appiconset"
for s in 16 32 128 256 512; do
  for x in 1 2; do
    px=$((s * x))
    rsvg-convert -w $px -h $px "$tmp/icon-night.svg" -o "$tmp/mac.png"
    magick "$tmp/mac.png" -background black -alpha remove -alpha off "PNG24:$mac/icon_${s}x${s}@${x}x.png"
  done
done
rm -rf "$tmp"
