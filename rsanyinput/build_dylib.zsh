#!/bin/zsh
# Builds the audio input fix library (recursos/libRSAnyInput.dylib) from
# rsanyinput.c, then runs the tests. The game is an Intel (x86_64) app, so the
# library is x86_64 only. -mmacosx-version-min keeps it loadable on older macOS:
# without it, clang marks the library for the macOS it was built on.
# Usage:  ./build_dylib.zsh        (then ../build.zsh to put it in the app)
set -e
DIR="${0:A:h}"
OUT="$DIR/../recursos/libRSAnyInput.dylib"
FW=(-framework CoreAudio -framework AudioToolbox -framework IOKit -framework CoreFoundation)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

echo "Testing (simulated interfaces: 1 to 12 channels, several rates)..."
clang -O2 -o "$TMP/layouts" "$DIR/test_layouts.c" $FW
"$TMP/layouts" > "$TMP/log" || { cat "$TMP/log"; echo "Tests failed: nothing was built."; exit 1; }
tail -1 "$TMP/log"

echo "Building..."
clang -arch x86_64 -dynamiclib -O2 -mmacosx-version-min=10.13 \
  -install_name @executable_path/libRSAnyInput.dylib \
  -o "$TMP/libRSAnyInput.dylib" "$DIR/rsanyinput.c" $FW
codesign -fs - "$TMP/libRSAnyInput.dylib"
cp "$TMP/libRSAnyInput.dylib" "$OUT"
echo "Done: $OUT"
