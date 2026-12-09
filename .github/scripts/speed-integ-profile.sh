#!/usr/bin/env bash

set -euo pipefail

out=$1
platform=$2
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
input=$out/photo-4321x3001.jpg
measure=dist-newstyle/sandbox-measure
flags="-DSANDBOX -ffp-contract=off -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
host="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c .github/scripts/sandbox-bench.c"

mkdir -p "$out"
clang --version | head -1 | tee "$out/compiler.txt"
lscpu > "$out/cpu.txt"

jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
clang -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $package/test/jpeg.c .github/scripts/speed-integ-photo.c -lm -o "$out/photo.exe"
"$out/photo.exe" 4321 3001 "$input"
md5sum "$input" | tee "$out/input.md5"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "clang|clang -O2" "gcc|gcc -O2" "perf|clang -O2 -g -fno-omit-frame-pointer"
cp "$measure"/*.exe "$out/"

variant() {
  local name=$1 compiler=$2 module=$3
  shift 3
  $compiler -O2 $flags "$@" $host "$module" -lpthread -lm -o "$out/sandbox-$name.exe"
}

variant bounds-clang clang $package/cbits/module.c -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 &
variant nodepth-clang clang .github/scripts/speed-integ-module.c -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1 &
variant bounds-gcc gcc $package/cbits/module.c -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 &
variant nodepth-gcc gcc .github/scripts/speed-integ-module.c -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1 &
wait

for round in 1 2; do
  for exe in native-clang sandbox-clang sandbox-bounds-clang sandbox-nodepth-clang native-gcc sandbox-gcc sandbox-bounds-gcc sandbox-nodepth-gcc; do
    for request in "0 261120" "4 14000"; do
      printf '%s\t%s\t' "$exe" "$round"
      SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 5 2000 2 $request "$input" || echo "exit $?"
    done
  done
done | tee "$out/times.tsv"

for exe in native-perf sandbox-perf; do
  for request in "0 261120" "4 14000"; do
    name=$exe-${request%% *}
    perf record -e cpu-clock -F 2999 --call-graph fp -o "$out/$name.data" -- env SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 \
      "$out/$exe.exe" prepare-time 3 2000 2 $request "$input"
    perf report -i "$out/$name.data" --stdio --no-children --sort symbol --percent-limit 0.05 > "$out/$name-self.txt"
    perf report -i "$out/$name.data" --stdio --children --sort symbol --percent-limit 0.3 -g none > "$out/$name-children.txt"
    rm "$out/$name.data"
  done
done
rm -f "$out"/*.exe
