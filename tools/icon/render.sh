#!/bin/sh
# Renders the app icon SVGs (and the connect screen's mark) into the asset catalog.  Usage: tools/icon/render.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../../Apps/FujiDrop/Assets.xcassets/AppIcon.appiconset"
tmp=$(mktemp -d)
python3 "$here/icon.py" "$tmp"
for m in light dark tinted; do
  rsvg-convert -w 1024 -h 1024 "$tmp/icon-$m.svg" -o "$tmp/$m.png"
  # App icons must be opaque RGB (no alpha channel).
  magick "$tmp/$m.png" -background black -alpha remove -alpha off "PNG24:$out/icon-$m.png"
done
rsvg-convert -w 600 -h 600 "$tmp/icon-mark.svg" -o "$here/../../Apps/FujiDrop/Assets.xcassets/KeepersMark.imageset/mark.png"
rm -rf "$tmp"
