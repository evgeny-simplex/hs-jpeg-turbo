#!/usr/bin/env bash

set -euo pipefail

out=$1
module=$2
package=JuicyPixels-sandbox
flags="-DSANDBOX -ffp-contract=off -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c"
input=$out/../steps/photo-4321x3001.jpg

mkdir -p "$out/m"
BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh profile "perf|clang -O2 -g -fno-omit-frame-pointer"
cp dist-newstyle/sandbox-measure/native-perf.exe "$out/"
cp .github/scripts/profile-module.c "$out/m/module.c"
for file in image-wasm.c image-wasm.h; do
  if [ -f "${MODULES:-}/module-$module/$file" ]; then
    cp "$MODULES/module-$module/$file" "$out/m/$file"
  else
    git show "$module:$package/cbits/$file" > "$out/m/$file"
  fi
done
clang -O2 -g -fno-omit-frame-pointer $flags -I "$out/m" $sources "$out/m/module.c" .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sandbox-perf.exe"
rm -rf "$out/m"

for exe in native-perf sandbox-perf; do
  for request in "0 261120" "4 14000"; do
    name=$exe-${request%% *}
    perf record -e cpu-clock -F 2999 -g -o "$out/$name.data" -- env SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 \
      "$out/$exe.exe" prepare-time 3 2000 2 $request "$input"
    perf report -i "$out/$name.data" --stdio --no-children --sort symbol --percent-limit 0.05 -g none > "$out/$name-self.txt"
    perf report -i "$out/$name.data" --stdio --children --sort symbol --percent-limit 0.3 -g none > "$out/$name-children.txt"
    rm "$out/$name.data"
  done
done
rm -f "$out"/*.exe
