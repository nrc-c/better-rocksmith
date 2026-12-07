#!/bin/zsh
# Builds the app and the folder to share:
#   ../compartilhar/Better Rocksmith/      BRs.app + README.txt
#   ../compartilhar/Better Rocksmith.zip   that folder, zipped
# Needs only the Command Line Tools (swiftc, iconutil). Usage:  ./build.zsh
# (The audio library has its own build: rsanyinput/build_dylib.zsh.)
set -e
SRC="${0:A:h}"
VERSION=$(<"$SRC/VERSION")           # the app's version, also the GitHub release tag (v1.0)
SHARE="${SRC:h}/compartilhar"
OUT="$SHARE/Better Rocksmith"
TMP=$(mktemp -d)
# Assembled and signed outside the Desktop: iCloud sync adds Finder attributes
# there while codesign runs, which makes it fail.
APP="$TMP/BRs.app"
trap 'rm -rf "$TMP"' EXIT

echo "Drawing the icon..."
swift "$SRC/icone/render_svg.swift" "$SRC/icone/icone-logo.svg" "$TMP/icon_1024.png" 1024
ISET="$TMP/AppIcon.iconset"; mkdir -p "$ISET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon_1024.png" --out "$ISET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon_1024.png" --out "$ISET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ISET" -o "$TMP/AppIcon.icns"

echo "Compiling (arm64 + x86_64)..."
for arch in arm64 x86_64; do
  swiftc -swift-version 5 -parse-as-library -O \
    -target $arch-apple-macos12.0 \
    "$SRC/BRs.swift" "$SRC/Songs.swift" -o "$TMP/BRs-$arch"
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "$TMP/BRs-arm64" "$TMP/BRs-x86_64" -output "$APP/Contents/MacOS/BRs"
cp -R "$SRC/recursos/" "$APP/Contents/Resources/"
cp "$TMP/AppIcon.icns" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/brs.zsh"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key><string>Better Rocksmith</string>
  <key>CFBundleName</key><string>Better Rocksmith</string>
  <key>CFBundleExecutable</key><string>BRs</string>
  <key>CFBundleIdentifier</key><string>local.brs.app</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

xattr -cr "$APP"
codesign --force --deep -s - "$APP"
codesign --verify --strict "$APP"
mkdir -p "$TMP/Better Rocksmith"
ditto "$APP" "$TMP/Better Rocksmith/BRs.app"
cp "$SRC/dist/README.txt" "$TMP/Better Rocksmith/README.txt"
(cd "$TMP" && ditto -c -k --norsrc --noextattr --noacl --keepParent "Better Rocksmith" "Better Rocksmith.zip")
mkdir -p "$SHARE"
rm -rf "$OUT" "$SHARE/Better Rocksmith.zip"
ditto "$TMP/Better Rocksmith" "$OUT"
cp "$TMP/Better Rocksmith.zip" "$SHARE/"
touch "$OUT/BRs.app"   # makes Finder pick up the new icon
echo "Done: $OUT"
