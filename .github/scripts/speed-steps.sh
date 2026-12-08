#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
package=JuicyPixels-sandbox
flags="-DSANDBOX -ffp-contract=off -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c"
inputs="$out/photo-4321x3001.jpg $FIXTURES/prepare/photo-4032x3024-progressive.jpg $FIXTURES/prepare/screenshot-5120x2880.png"

mkdir -p "$out"
lscpu > "$out/cpu.txt"
clang --version | head -1 > "$out/compilers.txt"
gcc --version | head -1 >> "$out/compilers.txt"
jpeg=jpeg-turbo/cbits
jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
clang -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $package/test/jpeg.c .github/scripts/profile-photo.c -lm -o "$out/photo.exe"
"$out/photo.exe" 4321 3001 "$out/photo-4321x3001.jpg"
rm "$out/photo.exe"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh steps "clang|clang -O2" "gcc|gcc -O2"
cp dist-newstyle/sandbox-measure/native-clang.exe dist-newstyle/sandbox-measure/native-gcc.exe "$out/"

module_file() {
  if [ -f "${MODULES:-}/module-$1/$2" ]; then
    cat "$MODULES/module-$1/$2"
  else
    git show "$1:$package/cbits/$2"
  fi
}

build() {
  local module=$1 name=${1:0:7}
  mkdir -p "$out/m-$name"
  cp .github/scripts/profile-module.c "$out/m-$name/module.c"
  module_file "$module" image-wasm.c > "$out/m-$name/image-wasm.c"
  module_file "$module" image-wasm.h > "$out/m-$name/image-wasm.h"
  clang -O2 $flags -I "$out/m-$name" $sources "$out/m-$name/module.c" .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sandbox-$name-clang.exe" &
  gcc -O2 $flags -I "$out/m-$name" $sources "$out/m-$name/module.c" .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sandbox-$name-gcc.exe" &
  wait
  rm -rf "$out/m-$name"
}

pending=0
for module in "$@"; do
  build "$module" &
  pending=$((pending + 1))
  if [ $((pending % 2)) = 0 ]; then
    wait
  fi
done
wait

run() {
  local exe=$1
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 4 14000 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 4 14000 $inputs
}

for exe in native-clang native-gcc; do
  run $exe | sed "s/^/$exe\t1\t/"
done > "$out/steps.tsv"
for module in "$@"; do
  for compiler in clang gcc; do
    run "sandbox-${module:0:7}-$compiler" | sed "s/^/sandbox-${module:0:7}-$compiler\t1\t/"
  done
done >> "$out/steps.tsv"
cat "$out/steps.tsv"
rm -f "$out"/*.exe
