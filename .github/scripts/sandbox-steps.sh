#!/usr/bin/env bash

set -euo pipefail

out=$1
rounds=$2
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
inputs="$out/photo-4321x3001.jpg $FIXTURES/prepare/photo-4032x3024-progressive.jpg $FIXTURES/prepare/screenshot-5120x2880.png"

mkdir -p "$out"
lscpu > "$out/cpu.txt"
clang --version | head -1 > "$out/compilers.txt"
gcc --version | head -1 >> "$out/compilers.txt"
jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
clang -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $package/test/jpeg.c .github/scripts/profile-photo.c -lm -o "$out/photo.exe"
"$out/photo.exe" 4321 3001 "$out/photo-4321x3001.jpg"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh steps "clang|clang -O2" "gcc|gcc -O2"
cp dist-newstyle/sandbox-measure/*.exe "$out/"

run() {
  local exe=$1
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 4 14000 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 4 14000 $inputs
}

for round in $(seq "$rounds"); do
  for exe in native-clang native-gcc sandbox-clang sandbox-gcc; do
    run $exe | sed "s/^/$exe\t$round\t/"
  done
done | tee "$out/steps.tsv"
rm -f "$out"/*.exe
