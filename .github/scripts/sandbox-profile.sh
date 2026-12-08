#!/usr/bin/env bash

set -euo pipefail

out=$1
platform=$2
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
input=$out/photo-4321x3001.jpg
measure=dist-newstyle/sandbox-measure
base_flags="-DSANDBOX -ffp-contract=off -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
other_sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c"
checked="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1"
guard="-DWASM_RT_MEMCHECK_GUARD_PAGES=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1"
nodepth="-DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1"

mkdir -p "$out"
clang --version | head -1 | tee "$out/compiler.txt"
lscpu > "$out/cpu.txt"

jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
clang -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $package/test/jpeg.c .github/scripts/profile-photo.c -lm -o "$out/photo.exe"
"$out/photo.exe" 4321 3001 "$input"
md5sum "$input" | tee "$out/input.md5"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "clang|clang -O2" "clang-O3|clang -O3" "perf|clang -O2 -g -fno-omit-frame-pointer"
for exe in "$measure"/*.exe; do
  cp "$exe" "$out/"
done

variant() {
  local name=$1 module=$2 flags=$3
  mkdir -p "$out/v-$name"
  cp .github/scripts/profile-module.c "$out/v-$name/module.c"
  cp "$module" "$out/v-$name/image-wasm.c"
  clang -O2 $base_flags $flags $other_sources "$out/v-$name/module.c" .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sandbox-$name.exe"
  rm -rf "$out/v-$name"
}

python3 -I .github/scripts/profile-strip-fuel.py $package/cbits/image-wasm.c "$out/nofuel.c" | tee "$out/nofuel.txt"
python3 -I .github/scripts/profile-strip-checks.py $package/cbits/image-wasm.c "$out/unchecked.c"
python3 -I .github/scripts/profile-strip-checks.py "$out/nofuel.c" "$out/bare.c"
variant checked $package/cbits/image-wasm.c "$checked" &
variant nofuel "$out/nofuel.c" "$checked" &
variant unchecked "$out/unchecked.c" "$checked" &
variant nodepth $package/cbits/image-wasm.c "-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 $nodepth" &
variant bare "$out/bare.c" "-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 $nodepth" &
wait
variant guard $package/cbits/image-wasm.c "$guard -DWASM_RT_STACK_DEPTH_COUNT=1 -g"
rm "$out/nofuel.c" "$out/unchecked.c" "$out/bare.c"

for exe in native-clang native-clang-O3 sandbox-clang sandbox-clang-O3 sandbox-checked sandbox-nofuel sandbox-unchecked sandbox-nodepth sandbox-bare sandbox-guard; do
  for request in "0 261120" "4 14000"; do
    printf '%s\t' "$exe"
    SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 7 2000 2 $request "$input" || echo "exit $?"
  done
done | tee "$out/times.tsv"

SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=0 gdb -batch -ex run -ex bt -ex "info registers" -ex "x/4i \$pc" \
  --args "$out/sandbox-guard.exe" prepare-time 1 2000 2 0 261120 "$input" > "$out/guard-crash.txt" 2>&1 || true

for exe in native-perf sandbox-perf; do
  for request in "0 261120" "4 14000"; do
    name=$exe-${request%% *}
    perf record -e cpu-clock -F 2999 --call-graph fp -o "$out/$name.data" -- env SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 \
      "$out/$exe.exe" prepare-time 3 2000 2 $request "$input"
    perf report -i "$out/$name.data" --stdio --no-children --sort symbol --percent-limit 0.05 > "$out/$name-self.txt"
    perf report -i "$out/$name.data" --stdio --children --sort symbol --percent-limit 0.3 -g none > "$out/$name-children.txt"
  done
done

for exe in native-perf sandbox-perf; do
  case $exe in
    native-*) prefix= ;;
    *) prefix=w2c_image_ ;;
  esac
  for request in "0 261120" "4 14000"; do
    SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=0 gdb -batch \
      -ex "break ${prefix}jpeg_turbo_encode" -ex "break ${prefix}scale_rgb8" -ex "break ${prefix}sharpen" -ex "break ${prefix}jpeg_start_decompress" \
      -ex "ignore 1 1000000" -ex "ignore 2 1000000" -ex "ignore 3 1000000" -ex "ignore 4 1000000" -ex run -ex "info breakpoints" \
      --args "$out/$exe.exe" prepare-time 1 2000 2 $request "$input" > "$out/calls-$exe-${request%% *}.txt" 2>&1 || true
  done
done
rm -f "$out"/*.exe
