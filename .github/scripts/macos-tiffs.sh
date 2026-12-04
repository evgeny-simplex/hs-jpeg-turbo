#!/usr/bin/env bash

set -euo pipefail

out=$1
tool=$RUNNER_TEMP/macos-tiffs-tool

rm -rf "$out"
mkdir -p "$out"
sw_vers | tee "$out/notes.txt"
swiftc -O .github/scripts/macos-tiffs.swift -o "$tool"
"$tool" write "$out"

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
mkdir -p "$codecs"
python3 -I .github/scripts/tiff-codecs.py "$codecs"
"$tool" decode "$out" "$codecs"/*.tiff "$images"/testfax3_bug54_1dnoEOL.tif "$images"/testfax4.tiff "$images"/logluv-3c-16b.tiff \
  "$images"/webp_lossless_rgba_alpha_fully_opaque.tif
