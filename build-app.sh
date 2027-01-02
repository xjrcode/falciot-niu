#!/bin/sh
# Builds the optimised program and wraps it as build/Niu.app (or as $APP when set).
# ARCH=arm64 or ARCH=x86_64 builds for Apple silicon or for Intel, this Mac's own when unset: one app for each, never a
# universal one. The other Mac's is built apart (.build/<arch>, build/<arch>/Niu.app).
set -e
cd "$(dirname "$0")"
# No Keychain or netrc lookups: every package, Sparkle's binary included, is public (SwiftPM otherwise asks the
# Keychain for credentials before it downloads a binary artifact).
HOST_ARCH=$(uname -m)
ARCH="${ARCH:-$HOST_ARCH}"
case "$ARCH" in arm64|x86_64) ;; *) echo "build-app.sh: ARCH must be arm64 or x86_64, not '$ARCH'" >&2; exit 1 ;; esac
export ARCH
if [ "$ARCH" = "$HOST_ARCH" ]; then
  SCRATCH=.build; DUCKDB=.build/duckdb; DEFAULT_APP=build/Niu.app; TRIPLE=()
else
  SCRATCH=".build/$ARCH"; DUCKDB=".build/duckdb-$ARCH"; DEFAULT_APP="build/$ARCH/Niu.app"; TRIPLE=(--triple "$ARCH-apple-macosx26.0")
fi
sh tools/duckdb.sh
swift build -c release --disable-keychain --disable-netrc --scratch-path "$SCRATCH" ${TRIPLE[@]+"${TRIPLE[@]}"}
# The version: shown in About, and the one updates compare (MECHANICS.md, "Updates"): change it to publish an update.
# BUILD, the build number (the release workflow's run number), is shown in About and is never offered as an update.
VERSION="${VERSION:-0.7.4}"
BUILD="${BUILD:-2}"
# The bundle to write; override it (APP=build/dev/Niu.app) to build beside a copy that is running.
APP="${APP:-$DEFAULT_APP}"
# Sparkle compares CFBundleVersion, which is VERSION: numbers only (1.2 or 1.2.3), never text.
echo "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' || { echo "build-app.sh: VERSION must be like 1.2 or 1.2.3, not '$VERSION'" >&2; exit 1; }
echo "$BUILD" | grep -Eq '^[0-9]+$' || { echo "build-app.sh: BUILD must be a number, not '$BUILD'" >&2; exit 1; }

# Updates (Sparkle; MECHANICS.md, "Updates"). Resources/sparkle-public-key.txt holds the public key that checks them;
# while it holds the placeholder (or anything that is not a key) the copy is built with updates off. UPDATES_RELEASE=1
# (set by the release workflow when it can sign the appcast) refuses to build without a key, and refuses the test
# overrides below.
# Each architecture has a feed of its own, so an update is always the same one (appcast.xml is Apple silicon's: the
# copies published before there was an Intel app read it).
FEED_URL="https://github.com/xjrcode/falciot-niu/releases/latest/download/appcast.xml"
[ "$ARCH" = arm64 ] || FEED_URL="https://github.com/xjrcode/falciot-niu/releases/latest/download/appcast-$ARCH.xml"
KEY_FILE="Resources/sparkle-public-key.txt"
BUNDLE_ID="xjrcode.niu"
UPDATE_TEST_PLIST=""
# For the end-to-end update test only: UPDATE_TEST=1 with UPDATE_FEED_URL, UPDATE_PUBLIC_KEY_FILE and UPDATE_BUNDLE_ID.
# Such a copy says so in its Info.plist (NiuUpdateTest), runs its updater with --profile and never relaunches itself.
if [ -n "${UPDATE_TEST:-}${UPDATE_FEED_URL:-}${UPDATE_PUBLIC_KEY_FILE:-}${UPDATE_BUNDLE_ID:-}" ]; then
  [ "${UPDATES_RELEASE:-}" != 1 ] || { echo "build-app.sh: a release build takes no UPDATE_TEST or UPDATE_* overrides" >&2; exit 1; }
  [ "${UPDATE_TEST:-}" = 1 ] || { echo "build-app.sh: UPDATE_FEED_URL, UPDATE_PUBLIC_KEY_FILE and UPDATE_BUNDLE_ID need UPDATE_TEST=1" >&2; exit 1; }
  FEED_URL="${UPDATE_FEED_URL:-$FEED_URL}"
  KEY_FILE="${UPDATE_PUBLIC_KEY_FILE:-$KEY_FILE}"
  BUNDLE_ID="${UPDATE_BUNDLE_ID:-$BUNDLE_ID}"
  UPDATE_TEST_PLIST="<key>NiuUpdateTest</key><true/>"
fi
UPDATE_KEY=$(head -n 1 "$KEY_FILE" 2>/dev/null | tr -d '[:space:]')
# A key is the base64 of 32 bytes.
if [ "$(printf '%s' "$UPDATE_KEY" | base64 -D 2>/dev/null | wc -c | tr -d ' ')" = 32 ]; then
  UPDATE_KEY_PLIST="<key>SUPublicEDKey</key><string>$UPDATE_KEY</string>"
elif [ "${UPDATES_RELEASE:-}" = 1 ]; then
  echo "build-app.sh: $KEY_FILE holds no public update key (still the placeholder?). A release that publishes an appcast" >&2
  echo "  must carry the public key of the SPARKLE_PRIVATE_KEY secret: see MECHANICS.md, \"Updates\", to make the pair." >&2
  exit 1
else
  echo "build-app.sh: no public update key in $KEY_FILE: this copy is built with updates off." >&2
  UPDATE_KEY_PLIST=""
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -f "$SCRATCH/release/Niu" "$APP/Contents/MacOS/Niu"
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
mkdir -p "$SCRATCH/icon"
# Absolute paths only: actool's helper process resolves relative ones against a working directory of its own.
case "$APP" in /*) ABS_APP="$APP" ;; *) ABS_APP="$(pwd)/$APP" ;; esac
if ! xcrun actool "$(pwd)/Resources/AppIcon.icon" --app-icon AppIcon --compile "$ABS_APP/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$(pwd)/$SCRATCH/icon/partial.plist" > "$SCRATCH/icon/actool.log" 2>&1; then
  echo "build-app.sh: actool failed compiling the icon; see $SCRATCH/icon/actool.log" >&2; exit 1
fi

# CFBundleDocumentTypes offers Niu in Finder's Open With for SQLite files (.sqlite, .sqlite3, .db, .db3: the system has
# no type for them, so one is imported) and for CSV and TSV files, as an alternate: it never takes over as the default
# app. The file arrives at AppDelegate.application(_:openFile:), which opens it as a connection.
# CFBundleVersion is VERSION, not BUILD: Sparkle compares it with the appcast's sparkle:version, so a rebuild of the
# same version is never offered (MECHANICS.md, "Updates"). The build number is NiuBuildNumber.
# SUShowReleaseNotes is left out: Sparkle's update window then shows the release notes the appcast item carries
# (tools/release-notes.py; MECHANICS.md, "Updates"). Set to false, it would hide them whatever the appcast holds.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Niu</string>
  <key>CFBundleDisplayName</key><string>Niu</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>Niu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>NiuBuildNumber</key><string>$BUILD</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>es</string><string>ca</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>SQLite database</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>xjrcode.niu.sqlite-database</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Delimited text</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.comma-separated-values-text</string>
        <string>public.tab-separated-values-text</string>
      </array>
    </dict>
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>xjrcode.niu.sqlite-database</string>
      <key>UTTypeDescription</key><string>SQLite database</string>
      <key>UTTypeConformsTo</key><array><string>public.database</string><string>public.data</string></array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>sqlite</string><string>sqlite3</string><string>db</string><string>db3</string></array>
      </dict>
    </dict>
  </array>
  <key>SUFeedURL</key><string>$FEED_URL</string>
  $UPDATE_KEY_PLIST
  <key>SUEnableSystemProfiling</key><false/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  $UPDATE_TEST_PLIST
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

# Sparkle.framework, from the binary artifact SwiftPM resolved (Package.swift pins its version), copied with ditto so
# its symlinks stay symlinks. Its XPC services are only needed by sandboxed apps (Sparkle's documentation): left out.
SPARKLE=$(find "$SCRATCH/artifacts" -type d -path '*/Sparkle.xcframework/macos-*/Sparkle.framework' -not -path '*/extract/*' -prune 2>/dev/null | head -n 1)
[ -n "$SPARKLE" ] || { echo "build-app.sh: Sparkle.framework not found under $SCRATCH/artifacts (swift build resolves it)" >&2; exit 1; }
FW="$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$APP/Contents/Frameworks"
mkdir -p "$APP/Contents/Frameworks"
cp -f "$DUCKDB/libduckdb.dylib" "$APP/Contents/Frameworks/libduckdb.dylib"
for f in MacOS/Niu Frameworks/libduckdb.dylib; do
  [ "$(lipo -archs "$APP/Contents/$f")" = "$ARCH" ] || { echo "build-app.sh: $f is not $ARCH only: $(lipo -archs "$APP/Contents/$f")" >&2; exit 1; }
done
ditto "$SPARKLE" "$FW"
# Include the project licence and third-party notices before code signing.
cp LICENSE NOTICE "$APP/Contents/Resources/"
FWV="$FW/Versions/$(readlink "$FW/Versions/Current")"
rm -rf "$FWV/XPCServices" "$FW/XPCServices"
# Signed from the inside out as Sparkle's documentation does it, ad hoc like the app (no Developer ID), then the app.
# SIGN_IDENTITY: the name of a "Developer ID Application" identity in the keychain. Without it the app is signed
# ad hoc, as a local build always was. With it, everything gets the hardened runtime and a secure timestamp, which
# is what notarization asks for.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [ "$SIGN_IDENTITY" = "-" ]; then APP_SIGN_FLAGS=(); NESTED_FLAGS=(-o runtime)
else APP_SIGN_FLAGS=(-o runtime --timestamp); NESTED_FLAGS=(-o runtime --timestamp); fi
codesign --force --sign "$SIGN_IDENTITY" "${NESTED_FLAGS[@]}" "$APP/Contents/Frameworks/libduckdb.dylib"
codesign --force --sign "$SIGN_IDENTITY" "${NESTED_FLAGS[@]}" "$FWV/Autoupdate"
codesign --force --sign "$SIGN_IDENTITY" "${NESTED_FLAGS[@]}" "$FWV/Updater.app"
codesign --force --sign "$SIGN_IDENTITY" "${NESTED_FLAGS[@]}" "$FW"
codesign --force --sign "$SIGN_IDENTITY" ${APP_SIGN_FLAGS[@]+"${APP_SIGN_FLAGS[@]}"} "$APP"
codesign --verify --deep --strict "$APP"

# NOTARY_PROFILE: a profile saved with `xcrun notarytool store-credentials <name>`. With it (and a Developer ID
# identity) the app is sent to Apple's notary service and the ticket is stapled to it, so it opens on any Mac with
# no warning even offline. This takes a few minutes and needs the network.
if [ -n "${NOTARY_PROFILE:-}" ]; then
  [ "$SIGN_IDENTITY" != "-" ] || { echo "NOTARY_PROFILE needs SIGN_IDENTITY (a Developer ID identity)." >&2; exit 1; }
  NOTARY_ZIP="$(mktemp -d)/Niu.zip"
  ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
  # NOTARY_KEYCHAIN: the keychain file that holds the profile, when it is not the login keychain (the workflow).
  xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" ${NOTARY_KEYCHAIN:+--keychain "$NOTARY_KEYCHAIN"} --wait
  xcrun stapler staple "$APP"
  spctl -a -vv "$APP"
fi
case "$APP" in /*) echo "Built $APP" ;; *) echo "Built $(pwd)/$APP" ;; esac
