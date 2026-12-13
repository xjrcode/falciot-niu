#!/bin/sh
# Builds the optimised program and wraps it as build/Niu.app (or as $APP when set).
set -e
cd "$(dirname "$0")"
swift build -c release
# The version shown in About. The release workflow sets VERSION from the tag (v1.2.3) and BUILD from the run number.
VERSION="${VERSION:-0.2}"
BUILD="${BUILD:-2}"
# The bundle to write; override it (APP=build/dev/Niu.app) to build beside a copy that is running.
APP="${APP:-build/Niu.app}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -f .build/release/Niu "$APP/Contents/MacOS/Niu"
# No debug map in the shipped binary: it names every object file by the absolute path of the build. The linker's
# signature goes first (strip would warn that it invalidates it); the bundle is signed again at the end.
codesign --remove-signature "$APP/Contents/MacOS/Niu"
xcrun strip -S "$APP/Contents/MacOS/Niu"
# The bundle's AppIcon.icns and Assets.car are written by actool below, from Resources/AppIcon.icon.
for l in Resources/*.lproj; do
  [ -d "$l" ] || continue
  mkdir -p "$APP/Contents/Resources/$(basename "$l")"; cp -f "$l"/* "$APP/Contents/Resources/$(basename "$l")/"
done

# The icon: Resources/AppIcon.icon is the Icon Composer file, drawn by hand and the icon's only source (nothing in
# this project writes it). actool compiles it into Assets.car, which macOS 26 draws with Liquid Glass and its dark and
# tinted variants (CFBundleIconName), and writes the bundle's AppIcon.icns from it (CFBundleIconFile). Xcode's actool is
# required. No accent colour is compiled or named (no NSAccentColorName): the app follows the system accent.
xcrun --find actool >/dev/null 2>&1 || { echo "build-app.sh: actool (Xcode) is needed to compile Resources/AppIcon.icon; install Xcode." >&2; exit 1; }
rm -f "$APP/Contents/Resources/Assets.car" "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.png"
mkdir -p .build/icon
# Absolute paths only: actool's helper process resolves relative ones against a working directory of its own.
case "$APP" in /*) ABS_APP="$APP" ;; *) ABS_APP="$(pwd)/$APP" ;; esac
if ! xcrun actool "$(pwd)/Resources/AppIcon.icon" --app-icon AppIcon --compile "$ABS_APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$(pwd)/.build/icon/partial.plist" > .build/icon/actool.log 2>&1; then
  echo "build-app.sh: actool failed compiling the icon; see .build/icon/actool.log" >&2; exit 1
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Niu</string>
  <key>CFBundleDisplayName</key><string>Niu</string>
  <key>CFBundleIdentifier</key><string>local.niu.app</string>
  <key>CFBundleExecutable</key><string>Niu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>es</string><string>ca</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
case "$APP" in /*) echo "Built $APP" ;; *) echo "Built $(pwd)/$APP" ;; esac
