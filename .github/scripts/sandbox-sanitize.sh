#!/usr/bin/env bash

set -euo pipefail

out=dist-newstyle/sandbox-sanitize
package=JuicyPixels-sandbox
library=$(sed -n '/^library$/,/^$/p' $package/$package.cabal)
options=$(echo "$library" | sed -n 's/^  cc-options: //p')
sources=$(echo "$library" | grep -oE 'cbits/[^ ]+\.c' | sed "s|^|$package/|")
inputs=$(ls jpeg-turbo/cbits/mozjpeg/testimages/*.jpg JuicyPixels-spng/cbits/libspng/tests/images/*.png "$WEBP_TEST_DATA"/*.webp "$FIXTURES"/bmp/*.bmp \
  "$FIXTURES"/tiff/*)
animations=$(ls "$FIXTURES"/animations/*.webp "$FIXTURES"/animations/partial-480x270.gif "$FIXTURES"/gif-suite/*.gif "$FIXTURES"/generated/webp-animation-*)
changed=$(ls "$FIXTURES"/animations/photo-480x270.webp "$FIXTURES"/animations/logo-1630x466-alpha.webp "$FIXTURES"/animations/partial-480x270.gif "$FIXTURES"/gif-suite/*.gif \
  "$FIXTURES"/bmp/pal4rletrns.bmp "$FIXTURES"/bmp/pal8rle.bmp "$FIXTURES"/bmp/rgb16-565.bmp "$FIXTURES"/bmp/rgba32-1.bmp "$FIXTURES"/tiff/pillow-rgb-tiff_lzw.tiff \
  "$FIXTURES"/tiff/pillow-rgba-packbits.tiff "$FIXTURES"/tiff/pillow-grey16.tiff "$FIXTURES"/tiff/pillow-palette.tiff "$FIXTURES"/tiff/pillow-ycbcr.tiff \
  "$FIXTURES"/tiff/tiffcp-rgb-tiled.tiff "$FIXTURES"/tiff/tiffcp-rgba-separate.tiff "$FIXTURES"/tiff/tiffcp-grey-lzw-predictor.tiff \
  "$FIXTURES"/tiff/pillow-rgb-tiff_adobe_deflate.tiff "$FIXTURES"/tiff/tiffcp-rgb-zip-predictor.tiff "$FIXTURES"/tiff/pillow-rgb-jpeg.tiff "$FIXTURES"/tiff/tiffcp-rgb-jpeg-tiled.tiff \
  "$FIXTURES"/tiff/tiffcp-float-rgba-linear-srgb-zip-predictor.tiff "$FIXTURES"/tiff/tiffcp-float16-rgb-lzw-predictor.tiff "$FIXTURES"/tiff/ojpeg_zackthecat_subsamp22_single_strip.tiff \
  "$FIXTURES"/tiff/pillow-bilevel-tiff_ccitt.tiff "$FIXTURES"/tiff/pillow-bilevel-tiff_raw_16.tiff "$FIXTURES"/tiff/tiffcp-bilevel-g3-2d-fill.tiff "$FIXTURES"/tiff/tiffcp-bilevel-g4.tiff \
  "$FIXTURES"/tiff/codec-next-2bit.tiff "$FIXTURES"/tiff/codec-sgilog-logl-float.tiff "$FIXTURES"/tiff/codec-sgilog24-logluv-float.tiff "$FIXTURES"/tiff/logluv-3c-16b.tiff)

sanitize() {
  local memory=$1 mmap=$2 side
  "$CC" -g -fsanitize=address,undefined -fno-sanitize-recover=undefined $options -DWASM_RT_USE_MMAP=$mmap -DSANDBOX -I $package/cbits -I $package/cbits/wasm2c \
    $sources .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sanitized-$memory.exe"
  {
    for side in 16384 64; do
      "$out/sanitized-$memory.exe" count $side $inputs
      "$out/sanitized-$memory.exe" count-changed $side $inputs
      "$out/sanitized-$memory.exe" frames-count $side $animations
    done
    "$out/sanitized-$memory.exe" frames-count-changed 64 $changed
  } > "$out/count-$memory.tsv"
}

rm -rf "$out"
mkdir -p "$out"
"$CC" --version | head -1
sanitize reserved 1
sanitize grown 0

python3 -I - "$out/count-reserved.tsv" "$out/count-grown.tsv" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import collections
import sys

FORMATS = {"1": "JPEG", "2": "PNG", "3": "WebP", "4": "GIF", "5": "BMP", "6": "TIFF"}
STATUSES = {"0": "decoded", "-7": "refused by the decoder", "-8": "refused at the memory limit", "-3": "out of memory", "-1": "trapped", "-2": "invalid output"}
counts = collections.Counter()
unexpected = []
for path, memory in zip(sys.argv[1:], ["reserved at the limit", "grown as needed"]):
    for line in open(path):
        name, fmt, side, _, _, _, status, *_ = line.rstrip("\n").split("\t")
        counts[(memory, FORMATS.get(fmt, "not detected"), STATUSES.get(status, f"status {status}"))] += 1
        if status not in ("0", "-7", "-8"):
            unexpected.append(f"{name} at {side}, memory {memory}: status {status}")
print("### Sandbox with address and undefined behaviour sanitizers, truncated and changed images")
print()
print("| Memory | Format | Outcome | Decodes |")
print("|---|---|---|---|")
for (memory, fmt, outcome), n in sorted(counts.items()):
    print(f"| {memory} | {fmt} | {outcome} | {n} |")
print()
print(f"{sum(counts.values())} decodes; {len(unexpected)} with another outcome")
for entry in unexpected[:20]:
    print(f"- {entry}")
sys.exit(1 if unexpected else 0)
PY
