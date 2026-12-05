#!/usr/bin/env bash

set -euo pipefail

out=dist-newstyle/sandbox-sanitize
package=JuicyPixels-sandbox
library=$(sed -n '/^library$/,/^$/p' $package/$package.cabal)
options=$(echo "$library" | sed -n 's/^  cc-options: //p')
sources=$(echo "$library" | grep -oE 'cbits/[^ ]+\.c' | sed "s|^|$package/|")
inputs=$(ls jpeg-turbo/cbits/mozjpeg/testimages/*.jpg JuicyPixels-spng/cbits/libspng/tests/images/*.png "$WEBP_TEST_DATA"/*.webp "$FIXTURES"/bmp/*.bmp \
  "$FIXTURES"/tiff/* "$FIXTURES"/colour/*)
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
  local memory=$1 mmap=$2 side file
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
  {
    SANDBOX_DEADLINE_MS=1 "$out/sanitized-$memory.exe" count 16384 $inputs
    SANDBOX_DEADLINE_MS=1 "$out/sanitized-$memory.exe" frames-count 16384 $animations
  } > "$out/deadline-$memory.tsv"
  {
    SANDBOX_BUDGET_BASE=1048576 "$out/sanitized-$memory.exe" count 16384 $inputs
    SANDBOX_BUDGET_BASE=1048576 "$out/sanitized-$memory.exe" frames-count 16384 $animations
  } > "$out/budget-$memory.tsv"
  SANDBOX_BUDGET_BASE=100000000 "$out/sanitized-$memory.exe" spin 5
  SANDBOX_DEADLINE_MS=20 "$out/sanitized-$memory.exe" spin 5
  SANDBOX_BUDGET_BASE=1000000 "$out/sanitized-$memory.exe" tree 24 "budget exceeded"
  SANDBOX_DEADLINE_MS=10000 "$out/sanitized-$memory.exe" tree 200 "sandbox trap 10"
  for file in "$FIXTURES"/workloads/tall-*; do
    SANDBOX_DEADLINE_MS=5 "$out/sanitized-$memory.exe" stop 5 "$file"
  done
}

rm -rf "$out"
mkdir -p "$out"
"$CC" --version | head -1
sanitize reserved 1
sanitize grown 0

python3 -I - "$out" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import collections
import os
import sys

FORMATS = {"1": "JPEG", "2": "PNG", "3": "WebP", "4": "GIF", "5": "BMP", "6": "TIFF"}
STATUSES = {"0": "decoded", "-7": "refused by the decoder", "-8": "refused at the memory limit", "-5": "stopped by the budget", "-6": "stopped by the deadline",
            "-3": "out of memory", "-1": "trapped", "-2": "invalid output"}
MEMORIES = {"reserved": "reserved at the limit", "grown": "grown as needed"}
RUNS = {"count": ("none", {"0", "-7", "-8"}), "deadline": ("deadline of 1 ms", {"0", "-6", "-7", "-8"}), "budget": ("budget of 1048576 iterations", {"0", "-5", "-7", "-8"})}
counts = collections.Counter()
unexpected = []
for memory, memory_title in MEMORIES.items():
    for run, (limits, accepted) in RUNS.items():
        for line in open(os.path.join(sys.argv[1], f"{run}-{memory}.tsv")):
            name, fmt, side, _, _, _, status, *_ = line.rstrip("\n").split("\t")
            counts[(memory_title, limits, FORMATS.get(fmt, "not detected"), STATUSES.get(status, f"status {status}"))] += 1
            if status not in accepted:
                unexpected.append(f"{name} at {side}, memory {memory_title}, limits {limits}: status {status}")
print("### Sandbox with address and undefined behaviour sanitizers, truncated and changed images, and decodes stopped by the deadline and the budget")
print()
print("| Memory | Limits | Format | Outcome | Decodes |")
print("|---|---|---|---|---|")
for (memory, limits, fmt, outcome), n in sorted(counts.items()):
    print(f"| {memory} | {limits} | {fmt} | {outcome} | {n} |")
print()
print(f"{sum(counts.values())} decodes; {len(unexpected)} with another outcome")
for entry in unexpected[:20]:
    print(f"- {entry}")
sys.exit(1 if unexpected else 0)
PY
