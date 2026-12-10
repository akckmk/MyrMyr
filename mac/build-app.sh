#!/bin/bash
# Builds MyrMyr.app for this Mac.
# Needs Xcode or the Command Line Tools (run `xcode-select --install` once).
# Each version is saved in its own folder under dist/, so older builds are never overwritten.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="0.6.0"
OUT="dist/MyrMyr-$VERSION"
APP="$OUT/MyrMyr.app"

if [ -e "$APP" ]; then
  echo "$APP already exists. Bump VERSION in build-app.sh (or move the old build) so it isn't overwritten."
  exit 1
fi

echo "Building MyrMyr $VERSION…"
# Compile outside the project folder: cloud-synced folders (Google Drive, iCloud)
# mangle the build's bundle directories while they're being written.
SCRATCH="$HOME/Library/Caches/MyrMyr/swift-build"
swift build -c release --scratch-path "$SCRATCH"
BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)/MyrMyr"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MyrMyr"
# Turn the 1024px PNG into the .icns the app uses.
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size*2)) $((size*2)) Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"

# Ad-hoc signature so macOS will run it on this Mac.
codesign --force --deep --sign - "$APP"

echo
echo "Built $APP"
echo "Open it with:  open \"$APP\""
