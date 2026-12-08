#!/usr/bin/env bash

set -euo pipefail

out=$1
platform=$2
local_dir=$3
loops_dir=$4
trellis_dir=$5
wabt_dir=$6
guest_dir=$7
bitbuf_dir=$8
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

BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "checked|gcc-11 -O2" "checked-clang|clang -O2" "perf-checked|gcc-11 -O2 $perf_flags"
mv "$measure"/*.exe "$out/"
git -C $jpeg/mozjpeg apply "$PWD/.github/scripts/speed-trellis.patch"
BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "trellis|gcc-11 -O2" "perf-trellis|gcc-11 -O2 $perf_flags"
git -C $jpeg/mozjpeg apply -R "$PWD/.github/scripts/speed-trellis.patch"
mv "$measure"/native-trellis.exe "$measure"/native-perf-trellis.exe "$out/"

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
  echo "local-clang|clang -O2|$local_dir|$checked"
  echo "local-trellis|gcc-11 -O2|$trellis_dir|$checked"
  echo "perf-local-trellis|gcc-11 -O2 $perf_flags|$trellis_dir|$checked"
  echo "local-grow|gcc-11 -O2|$local_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "local-grow-clang-O3|clang -O3|$local_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "wabt|gcc-11 -O2|$wabt_dir|$checked"
  echo "wabt-grow|gcc-11 -O2|$wabt_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "wabt-grow-clang-O3|clang -O3|$wabt_dir|$checked -DWASM_RT_USE_MMAP=0"
  echo "guest-O3|gcc-11 -O2|$guest_dir|$checked"
  echo "guest-O3-clang|clang -O2|$guest_dir|$checked"
  echo "bitbuf|gcc-11 -O2|$bitbuf_dir|$checked"
  echo "perf-bitbuf|gcc-11 -O2 $perf_flags|$bitbuf_dir|$checked"
  echo "perf-local|gcc-11 -O2 $perf_flags|$local_dir|$checked"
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
  timed native-trellis native-trellis
  for variant in checked checked-clang local local-clang local-trellis local-grow local-grow-clang-O3 wabt wabt-grow wabt-grow-clang-O3 guest-O3 \
    guest-O3-clang bitbuf; do
    timed "sandbox-$variant" "$variant"
  done
} | tee "$out/times.tsv"

sudo sysctl -w kernel.perf_event_paranoid=-1
groups=(
  "photo-fitted|2000 2 0 261120|2000 2 4 14000|photo-4321x3001.jpg"
  "progressive-halved|4320 0 0 261120|4320 0 4 14000|progressive-1600x1200.jpg"
  "png-halved|4320 0 0 261120|4320 0 4 14000|photo-900x700.png"
)
for exe in native-perf-checked native-perf-trellis sandbox-perf-checked sandbox-perf-local sandbox-perf-local-trellis sandbox-perf-bitbuf; do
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
