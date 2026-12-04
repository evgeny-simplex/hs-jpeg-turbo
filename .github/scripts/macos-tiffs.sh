#!/usr/bin/env bash

set -euo pipefail

out=$1
tool=$RUNNER_TEMP/macos-tiffs-tool

rm -rf "$out"
mkdir -p "$out"
sw_vers | tee "$out/notes.txt"
swiftc -O .github/scripts/macos-tiffs.swift -o "$tool"
"$tool" write "$out"
"$tool" render "$out" "$out"/pasteboard-nsimage-exr.tiff "$out"/pasteboard-nsimage-png-rgba16.tiff

copy() {
  local name=$1
  shift
  "$tool" clear "$out"
  if "$@"; then
    sleep 2
    "$tool" pasteboard "$out" "$name"
  else
    echo "$name: copy failed" >> "$out/notes.txt"
  fi
}

keys() {
  osascript -e "tell application \"$1\" to activate" -e 'delay 2' -e "tell application \"System Events\" to keystroke \"$2\" using command down" \
    -e 'delay 1' -e 'tell application "System Events" to keystroke "c" using command down'
}

screencapture -x -t tiff "$out/screencapture-file.tiff" || echo "screencapture-file: failed" >> "$out/notes.txt"
copy screencapture-clipboard screencapture -x -c
open -a Preview "$out/source-png-rgba.png" || echo "preview: open failed" >> "$out/notes.txt"
sleep 5
copy preview-copy keys Preview a
osascript -e 'tell application "Preview" to quit' || true
osascript -e "tell application \"Finder\" to reveal (POSIX file \"$out/safari-png-rgba.tiff\" as alias)" || echo "finder: reveal failed" >> "$out/notes.txt"
sleep 2
copy finder-copy keys Finder c

codecs=$RUNNER_TEMP/tiff-codecs
images=JuicyPixels-sandbox/guest/libtiff/test/images
libtiff=$RUNNER_TEMP/libtiff
lerc=$RUNNER_TEMP/lerc

install_lerc() {
  git clone --quiet https://github.com/Esri/lerc "$lerc/src" &&
    git -C "$lerc/src" checkout --quiet fbeb481120b79d05163f8544c645e9975920526f &&
    cmake -S "$lerc/src" -B "$lerc/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$lerc" > /dev/null &&
    cmake --build "$lerc/build" --target install --parallel > /dev/null
}

encode() {
  local codec=$1 source=$2
  shift 2
  if ! "$libtiff/tools/tiffcp" -c "$codec" "$@" "$images/$source" "$codecs/codec-$codec.tiff"; then
    echo "tiffcp -c $codec: failed" >> "$out/notes.txt"
    rm -f "$codecs/codec-$codec.tiff"
  fi
}

mkdir -p "$codecs"
python3 -I .github/scripts/tiff-codecs.py "$codecs"
brew install --quiet jbigkit zstd > /dev/null || echo "brew: jbigkit or zstd not installed" >> "$out/notes.txt"
install_lerc || echo "lerc: not installed" >> "$out/notes.txt"
cmake -S JuicyPixels-sandbox/guest/libtiff -B "$libtiff" -DCMAKE_PREFIX_PATH="$(brew --prefix);$lerc" -DBUILD_SHARED_LIBS=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF \
  -Dtiff-docs=OFF -Dtiff-cxx=OFF -Djbig=ON -Dlerc=ON -Dzstd=ON > /dev/null
cmake --build "$libtiff" --target tiffcp --parallel > /dev/null
encode zstd minisblack-1c-8b.tiff
encode lerc minisblack-1c-8b.tiff
encode jbig miniswhite-1c-1b.tiff -r 409
"$tool" decode "$out" "$codecs"/*.tiff "$images"/testfax3_bug54_1dnoEOL.tif "$images"/testfax4.tiff "$images"/logluv-3c-16b.tiff \
  "$images"/webp_lossless_rgba_alpha_fully_opaque.tif
