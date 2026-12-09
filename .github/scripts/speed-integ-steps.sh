#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
package=JuicyPixels-sandbox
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
clang -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $package/test/jpeg.c .github/scripts/speed-integ-photo.c -lm -o "$out/photo.exe"
"$out/photo.exe" 4321 3001 "$out/photo-4321x3001.jpg"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh steps "clang|clang -O2" "gcc|gcc -O2"
cp dist-newstyle/sandbox-measure/native-clang.exe dist-newstyle/sandbox-measure/native-gcc.exe "$out/"

steps=()
for step in "$@"; do
  commit=${step%%+*}
  check=-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1
  case $step in
    *+guard) check=-DWASM_RT_MEMCHECK_GUARD_PAGES=1 ;;
  esac
  dir=$out/src-$commit
  mkdir -p "$dir"
  git archive "$commit" $package/cbits .github/scripts/sandbox-bench.c | tar -x -C "$dir"
  flags="-DSANDBOX -ffp-contract=off $check -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $dir/$package/cbits -I $dir/$package/cbits/wasm2c"
  sources="$dir/$package/cbits/aeabi.c $dir/$package/cbits/host.c $dir/$package/cbits/clock.c $dir/$package/cbits/module.c $dir/$package/cbits/wasm2c/wasm-rt-mem-impl.c $dir/.github/scripts/sandbox-bench.c"
  name=${step:0:7}${step#"$commit"}
  name=${name/+/-}
  clang -O2 $flags $sources -lpthread -lm -o "$out/sandbox-$name-clang.exe" &
  gcc -O2 $flags $sources -lpthread -lm -o "$out/sandbox-$name-gcc.exe" &
  wait
  rm -rf "$dir"
  steps+=("$name")
done

run() {
  local exe=$1
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 4320 0 4 14000 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 0 261120 $inputs
  SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 2000 2 4 14000 $inputs
}

for round in 1 2; do
  for exe in native-clang native-gcc; do
    run $exe | sed "s/^/$exe\t$round\t/"
  done
  for name in "${steps[@]}"; do
    for compiler in clang gcc; do
      run "sandbox-$name-$compiler" | sed "s/^/sandbox-$name-$compiler\t$round\t/"
    done
  done
done | tee "$out/steps.tsv"
rm -f "$out"/*.exe
