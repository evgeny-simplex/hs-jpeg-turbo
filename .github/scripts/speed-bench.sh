#!/usr/bin/env bash

set -euo pipefail

out=$1
platform=$2
local_dir=$3
loops_dir=$4
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
measure=dist-newstyle/sandbox-measure
inputs=$out/inputs
frequency=1999
checked="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1"
guard="-DWASM_RT_MEMCHECK_GUARD_PAGES=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1 -DWASM_RT_STACK_DEPTH_COUNT=1"
nodepth="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1"
bare="-DWASM_RT_MEMCHECK_GUARD_PAGES=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1 -DWASM_RT_NONCONFORMING_UNCHECKED_STACK_EXHAUSTION=1"
perf_flags="-g -fno-omit-frame-pointer"

mkdir -p "$out" "$inputs" "$out/nofuel"
{
  gcc-11 --version | head -1
  clang --version | head -1
  perf --version
  lscpu
} > "$out/machine.txt"
cat "$out/machine.txt"

jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
gcc-11 -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $jpeg/encode.c $package/test/jpeg.c .github/scripts/speed-inputs.c -lm -o "$out/inputs.exe"
"$out/inputs.exe" "$inputs"
python3 -I .github/scripts/speed-png.py "$inputs/photo-900x700.rgb" 900 700 "$inputs/photo-900x700.png"
rm "$inputs/photo-900x700.rgb" "$out/inputs.exe"
md5sum "$inputs"/* | tee "$out/inputs.md5"

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "checked|gcc-11 -O2" "checked-O3|gcc-11 -O3" "checked-clang|clang -O2" \
  "checked-clang-O3|clang -O3" "perf-checked|gcc-11 -O2 $perf_flags"
mv "$measure"/*.exe "$out/"

python3 -I .github/scripts/speed-strip-fuel.py $package/cbits/image-wasm.c "$out/nofuel/image-wasm.c" | tee "$out/nofuel.txt"
cp $package/cbits/image-wasm.h "$out/nofuel/"
for module in "$local_dir" "$loops_dir"; do
  if cmp -s $package/cbits/image-wasm.h "$module/image-wasm.h"; then
    echo "the header of $module equals the committed header"
  else
    diff $package/cbits/image-wasm.h "$module/image-wasm.h" || true
  fi
done

variant() {
  local name=$1 cc=$2 module=$3 flags=$4 dir=$out/v-$1
  mkdir -p "$dir"
  cp .github/scripts/speed-module.c "$dir/module.c"
  cp "$module/image-wasm.c" "$module/image-wasm.h" $package/cbits/host.c "$dir/"
  $cc -DSANDBOX -ffp-contract=off -DWASM_RT_MAX_CALL_STACK_DEPTH=128 $flags -I "$dir" -I $package/cbits -I $package/cbits/wasm2c $package/cbits/aeabi.c \
    "$dir/host.c" $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c "$dir/module.c" .github/scripts/sandbox-bench.c -lpthread -lm \
    -o "$out/sandbox-$name.exe"
  rm -rf "$dir"
  echo "built sandbox-$name"
}

{
  echo "local|gcc-11 -O2|$local_dir|$checked"
  echo "local-O3|gcc-11 -O3|$local_dir|$checked"
  echo "local-clang|clang -O2|$local_dir|$checked"
  echo "local-clang-O3|clang -O3|$local_dir|$checked"
  echo "loops|gcc-11 -O2|$loops_dir|$checked"
  echo "loops-O3|gcc-11 -O3|$loops_dir|$checked"
  echo "loops-clang|clang -O2|$loops_dir|$checked"
  echo "nofuel|gcc-11 -O2|$out/nofuel|$checked"
  echo "guard|gcc-11 -O2|$package/cbits|$guard"
  echo "local-guard|gcc-11 -O2|$local_dir|$guard"
  echo "nodepth|gcc-11 -O2|$package/cbits|$nodepth"
  echo "bare|gcc-11 -O2|$out/nofuel|$bare"
  echo "grow|gcc-11 -O2|$package/cbits|$checked -DWASM_RT_USE_MMAP=0"
  echo "local-grow|gcc-11 -O2|$local_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "grow-clang-O3|clang -O3|$package/cbits|$checked -DWASM_RT_USE_MMAP=0"
  echo "local-grow-clang-O3|clang -O3|$local_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "perf-local|gcc-11 -O2 $perf_flags|$local_dir|$checked"
  echo "perf-loops|gcc-11 -O2 $perf_flags|$loops_dir|$checked"
  echo "perf-nofuel|gcc-11 -O2 $perf_flags|$out/nofuel|$checked"
  echo "perf-guard|gcc-11 -O2 $perf_flags|$package/cbits|$guard"
  echo "perf-nodepth|gcc-11 -O2 $perf_flags|$package/cbits|$nodepth"
  echo "perf-bare|gcc-11 -O2 $perf_flags|$out/nofuel|$bare"
} > "$out/variants.txt"
export -f variant
export out package
tr '\n' '\0' < "$out/variants.txt" | xargs -0 -P 3 -I {} bash -c 'IFS="|" read -r name cc module flags <<< "$1"; variant "$name" "$cc" "$module" "$flags"' _ {}

cases=(
  "photo-fitted-file|2000 2 0 261120|photo-4321x3001.jpg"
  "photo-fitted-uri|2000 2 4 14000|photo-4321x3001.jpg"
  "photo-halved-file|4320 0 0 261120|photo-4321x3001.jpg"
  "photo-halved-uri|4320 0 4 14000|photo-4321x3001.jpg"
  "progressive-halved-file|4320 0 0 261120|progressive-1600x1200.jpg"
  "progressive-halved-uri|4320 0 4 14000|progressive-1600x1200.jpg"
  "png-halved-file|4320 0 0 261120|photo-900x700.png"
  "png-halved-uri|4320 0 4 14000|photo-900x700.png"
)

timed() {
  local exe=$1 label=$2 case_ name request file
  shift 2
  for case_ in "${cases[@]}"; do
    IFS="|" read -r name request file <<< "$case_"
    printf '%s\t%s\t' "$label" "$name"
    env "$@" SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 $request "$inputs/$file" || echo "exit status $?"
  done
}

{
  timed native-checked native
  timed native-checked native-c JSIMD_FORCENONE=1
  timed native-checked-clang native-clang
  for variant in checked checked-O3 checked-clang checked-clang-O3 local local-O3 local-clang local-clang-O3 loops loops-O3 loops-clang nofuel guard \
    local-guard nodepth bare grow local-grow grow-clang-O3 local-grow-clang-O3; do
    timed "sandbox-$variant" "$variant"
  done
} | tee "$out/times.tsv"

sudo sysctl -w kernel.perf_event_paranoid=-1
groups=(
  "photo-fitted|2000 2 0 261120|2000 2 4 14000|photo-4321x3001.jpg"
  "progressive-halved|4320 0 0 261120|4320 0 4 14000|progressive-1600x1200.jpg"
  "png-halved|4320 0 0 261120|4320 0 4 14000|photo-900x700.png"
)
for exe in native-perf-checked sandbox-perf-checked sandbox-perf-local sandbox-perf-loops sandbox-perf-nofuel sandbox-perf-guard sandbox-perf-nodepth \
  sandbox-perf-bare; do
  for group in "${groups[@]}"; do
    IFS="|" read -r name first second file <<< "$group"
    data=$out/$exe-$name.data
    if perf record -q -e cpu-clock -F $frequency --call-graph fp -o "$data" -- env SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 \
      bash -c "\"$out/$exe.exe\" prepare-time 1 $first \"$inputs/$file\" && \"$out/$exe.exe\" prepare-time 1 $second \"$inputs/$file\"" > /dev/null; then
      perf report -i "$data" --stdio --no-children --sort symbol -n --percent-limit 0.1 > "$out/$exe-$name-self.txt" 2> /dev/null
      perf report -i "$data" --stdio --children --sort symbol -n -g none --percent-limit 0.5 > "$out/$exe-$name-children.txt" 2> /dev/null
    else
      echo "perf of $exe on $name failed"
    fi
    rm -f "$data"
  done
done
rm -f "$out"/*.exe
rm -rf "$out/nofuel"
python3 -I .github/scripts/speed-report.py "$out" "$platform" $frequency | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
