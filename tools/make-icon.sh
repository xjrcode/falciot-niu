#!/bin/sh
# The app icon is Resources/AppIcon.icon, drawn by hand in Icon Composer (layers, fill, glass, and the dark and tinted
# variants). It is the only source: nothing here writes it, and build-app.sh compiles it with actool into the bundle
# (Assets.car for macOS 26, AppIcon.icns as the fallback).
#
# This script makes the one flat copy that cannot come from the system: the website's docs/img/icon.png (256 px), the
# icon as actool renders it (tile, margin and shadow, light appearance). Without a docs/img folder there is nothing to do.
# Run from anywhere: tools/make-icon.sh
set -e
cd "$(dirname "$0")/.."
ICON="$PWD/Resources/AppIcon.icon"
[ -f "$ICON/icon.json" ] || { echo "make-icon.sh: Resources/AppIcon.icon not found" >&2; exit 1; }
[ -d docs/img ] || { echo "make-icon.sh: no docs/img folder, nothing to make (the build reads Resources/AppIcon.icon itself)"; exit 0; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/out" "$T/set.iconset"
# actool needs absolute paths.
xcrun actool "$ICON" --app-icon AppIcon --compile "$T/out" --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$T/partial.plist" > "$T/actool.log" 2>&1 || { cat "$T/actool.log" >&2; exit 1; }
iconutil -c iconset "$T/out/AppIcon.icns" -o "$T/set.iconset"
SRC="$T/set.iconset/icon_128x128@2x.png"
[ -f "$SRC" ] || { echo "make-icon.sh: actool wrote no 256 px icon" >&2; exit 1; }
cp "$SRC" docs/img/icon.png
echo "Wrote docs/img/icon.png from Resources/AppIcon.icon"
