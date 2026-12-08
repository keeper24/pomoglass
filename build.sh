#!/bin/zsh
# Builds PomoGlass.app next to this script, with swiftc only (no Xcode project).
# Usage: ./build.sh [--install | --release]
#   --install  also copies the app to ~/Applications and opens it
#   --release  builds a universal (Apple Silicon + Intel) app and zips it to
#              build/PomoGlass-<version>.zip for a GitHub release / the Homebrew cask
set -euo pipefail
cd "$(dirname "$0")"

NAME=PomoGlass
BUNDLE_ID=io.github.keeper24.pomoglass
VERSION=1.0.4
APP="build/$NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

compile() {   # compile <arch> <output>
  swiftc -O -parse-as-library -swift-version 5 \
    -target "$1-apple-macos26.0" \
    PomoGlass.swift -o "$2"
}

if [[ "${1:-}" == "--release" ]]; then
  compile arm64  "build/$NAME-arm64"
  compile x86_64 "build/$NAME-x86_64"
  lipo -create "build/$NAME-arm64" "build/$NAME-x86_64" -output "$APP/Contents/MacOS/$NAME"
  rm "build/$NAME-arm64" "build/$NAME-x86_64"
else
  compile "$(uname -m)" "$APP/Contents/MacOS/$NAME"
fi

# Translations (en, tr, ...): macOS picks the user's system language.
cp -R Resources/*.lproj "$APP/Contents/Resources/"

# App icon: Icon/PomoGlass.icon (Icon Composer format) compiled by Xcode's actool into
# Assets.car (Liquid Glass, with dark/clear/tinted looks) plus a fallback .icns.
ICON_KEYS=""
if [[ -d Icon/PomoGlass.icon ]]; then
  if xcrun actool Icon/PomoGlass.icon --compile "$APP/Contents/Resources" \
       --platform macosx --minimum-deployment-target 26.0 --app-icon PomoGlass \
       --output-partial-info-plist build/icon-info.plist >/dev/null 2>build/actool.log; then
    ICON_KEYS="<key>CFBundleIconName</key><string>PomoGlass</string><key>CFBundleIconFile</key><string>PomoGlass</string>"
  else
    echo "warning: app icon not compiled (see build/actool.log)" >&2
    [[ "${1:-}" == "--release" ]] && exit 1
  fi
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>tr</string></array>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  $ICON_KEYS
</dict>
</plist>
PLIST

# Ad-hoc signature: enough to run locally. Distributing a prebuilt app without
# Gatekeeper warnings needs a Developer ID signature and notarization.
codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"

if [[ "${1:-}" == "--release" ]]; then
  ZIP="build/$NAME-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"   # ditto keeps the bundle's signature intact
  echo "Release archive: $ZIP"
  shasum -a 256 "$ZIP"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x "$NAME" 2>/dev/null || true
  sleep 0.5                                   # let the old instance quit before reopening
  mkdir -p ~/Applications
  rm -rf ~/Applications/"$NAME.app"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"$NAME.app"
  echo "Installed to ~/Applications/$NAME.app"
fi
