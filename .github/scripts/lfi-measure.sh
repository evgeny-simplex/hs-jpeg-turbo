#!/usr/bin/env bash

set -euo pipefail

out=$1
root=$PWD
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
package=JuicyPixels-sandbox
webp=$package/guest/libwebp
spng=JuicyPixels-spng/cbits
jpeg=jpeg-turbo/cbits
tiff=$package/guest/libtiff
zlib=$package/guest/zlib
skcms=$package/guest/skcms
arch=$(uname -m)
workloads=$(ls "$FIXTURES"/workloads/*)
prepare=$(ls "$FIXTURES"/prepare/*)
bounds="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1"
guard="-DWASM_RT_MEMCHECK_GUARD_PAGES=1 -DWASM_RT_SKIP_SIGNAL_RECOVERY=1"
variants=()

jpeg_native() {
  cat $package/guest/mozjpeg.txt
  if [ "$arch" = aarch64 ]; then
    sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p"
  fi
}

absolute() {
  sed "s|^|$root/|"
}

jpeg_sources=$(jpeg_native | absolute)
png_sources=$(absolute < $package/guest/libspng.txt)
webp_sources=$(absolute < $package/guest/libwebp.txt)
tiff_sources=$(absolute < $package/guest/libtiff.txt)
zlib_sources=$(absolute < $package/guest/zlib.txt)
skcms_sources=$(absolute < $package/guest/skcms.txt)

build_native() {
  local name=$1 command=$2 libs=$3 dir=$out/obj-$1
  local neon=
  if [ "$arch" = aarch64 ]; then
    neon=-DNEON_INTRINSICS
  fi
  rm -rf "$dir"
  mkdir -p "$dir/jpeg" "$dir/png" "$dir/webp" "$dir/wuffs" "$dir/tiff" "$dir/zlib" "$dir/skcms" "$dir/prepare"
  (cd "$dir/jpeg" && $command -DBMP_SUPPORTED -DPPM_SUPPORTED $neon -iquote "$root/$package/guest" -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" \
    -c $jpeg_sources "$root/$package/guest/jpeg.c" "$root/$jpeg/encode.c")
  (cd "$dir/png" && $command -DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -iquote "$root/$package/guest" \
    -I "$root/$spng" -I "$root/$spng/libspng/spng" -I "$root/$spng/miniz" -c $png_sources "$root/$package/guest/decode.c" "$root/$package/guest/png.c")
  (cd "$dir/webp" && $command -DNDEBUG -iquote "$root/$package/guest" -I "$root/$webp" -c $webp_sources "$root/$package/guest/webp.c" \
    "$root/$package/guest/frames.c")
  (cd "$dir/wuffs" && $command -iquote "$root/$package/guest" -c "$root/$package/guest/wuffs.c" "$root/$package/guest/gif.c" "$root/$package/guest/bmp.c")
  (cd "$dir/tiff" && $command -iquote "$root/$package/guest" -I "$root/$tiff/libtiff" -I "$root/$zlib" -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" \
    -c $tiff_sources "$root/$package/guest/tiff.c")
  (cd "$dir/zlib" && $command -DNO_GZIP -c $zlib_sources)
  (cd "$dir/prepare" && $command -DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -iquote "$root/$package/guest" \
    -I "$root/$package/guest/stb" -I "$root/$spng" -I "$root/$spng/libspng/spng" -I "$root/$spng/miniz" -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" \
    -c "$root/$package/guest/prepare.c" "$root/$package/guest/stbir.c")
  (cd "$dir/skcms" && $command -fno-exceptions -fno-rtti -fno-threadsafe-statics -DNDEBUG -DSKCMS_HAS_MUSTTAIL=0 -DSKCMS_FORCE_BASELINE \
    -DSKCMS_DISABLE_HSW -DSKCMS_DISABLE_SKX -c $skcms_sources && $command -iquote "$root/$package/guest" -I "$root/$skcms" -c "$root/$package/guest/colour.c")
  $command -DSANDBOX_DEFAULT_MEMORY_MB=512 -iquote $package/guest -I $package/cbits "$dir"/*/*.o $package/cbits/clock.c .github/scripts/sandbox-bench.c $libs \
    -o "$out/$name.exe"
  rm -rf "$dir"
}

build_sandbox() {
  local name=$1 command=$2 flags=$3
  $command -DSANDBOX -DSANDBOX_DEFAULT_MEMORY_MB=512 -ffp-contract=off -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 $flags \
    -I $package/cbits -I $package/cbits/wasm2c $package/cbits/aeabi.c $package/cbits/host.c $package/cbits/module.c $package/cbits/clock.c \
    $package/cbits/wasm2c/wasm-rt-mem-impl.c .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/$name.exe"
}

build_lfi() {
  local name=$1 guest=$2
  bash .github/scripts/lfi-image.sh "$guest" "$out/$name-image.c"
  gcc -O2 -DSANDBOX -DSANDBOX_DEFAULT_MEMORY_MB=512 -I $package/cbits -I "$LFI/include" $package/cbits/lfi-host.c "$out/$name-image.c" \
    $package/cbits/clock.c .github/scripts/sandbox-bench.c "$LFI/lib/liblfi.a" -lstdc++ -lpthread -lm -o "$out/$name.exe"
}

runner() {
  case $1 in
    lfi-*-each) echo "env SANDBOX_LFI_VERIFY=each $out/${1%-each}.exe" ;;
    lfi-*-none) echo "env SANDBOX_LFI_VERIFY=none $out/${1%-none}.exe" ;;
    *) echo "$out/$1.exe" ;;
  esac
}

pids=()

start() {
  "$@" &
  pids+=($!)
}

finish() {
  local pid
  for pid in "${pids[@]}"; do
    wait "$pid"
  done
  pids=()
}

rm -rf "$out"
mkdir -p "$out"

{
  echo "### $arch: compilers"
  echo '```'
  gcc --version | head -1
  clang --version | head -1
  echo '```'
} | tee -a "$summary"

build_lfi lfi-O2 "$GUESTS/guest-O2.lfi"
build_lfi lfi-O3 "$GUESTS/guest-O3.lfi"
start build_native native-gcc "gcc -O2 -ffp-contract=off" "-lpthread -lm"
start build_sandbox wasm2c-gcc-O2 "gcc -O2" "$bounds"
finish
start build_sandbox wasm2c-gcc-O3 "gcc -O3" "$bounds"
start build_sandbox wasm2c-gcc-O2-guard "gcc -O2" "$guard"
finish
start build_sandbox wasm2c-gcc-O3-guard "gcc -O3" "$guard"
start build_sandbox wasm2c-clang-O3 "clang -O3" "$bounds"
finish
variants+=(native-gcc wasm2c-gcc-O2 wasm2c-gcc-O3 wasm2c-gcc-O2-guard wasm2c-gcc-O3-guard wasm2c-clang-O3 lfi-O2 lfi-O3 lfi-O2-each)
if [ "$arch" = x86_64 ]; then
  variants+=(lfi-O2-none lfi-O3-none)
fi

{
  echo "### $arch: sizes"
  echo '```'
  size "$out"/*.exe "$GUESTS"/*.lfi || true
  echo '```'
} | tee -a "$summary"

export SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=0
checked=()
for variant in "${variants[@]}"; do
  run=$(runner "$variant")
  mkdir -p "$out/check-$variant" "$out/prepared-$variant"
  echo "checking $variant: $run"
  if $run check "$out/check-$variant" 16384 $workloads && $run prepare-check "$out/prepared-$variant" 4320 0 0 261120 $prepare &&
    $run prepare-check "$out/prepared-$variant" 2000 2 0 261120 $prepare; then
    checked+=("$variant")
  else
    echo "$variant failed with status $?" | tee -a "$summary"
    LFI_VERBOSE=1 $run check "$out/check-$variant" 16384 $(ls "$FIXTURES"/workloads/* | head -1) 2>&1 | grep -i -E "verif|error|fail|invalid|unknown" | head -40 || true
    head -c 300 "$out/check-$variant"/* 2>/dev/null | head -20 || true
  fi
done

measured=()
for variant in "${checked[@]}"; do
  run=$(runner "$variant")
  echo "measuring $variant"
  if $run time 9 16384 $workloads > "$out/time-$variant.tsv" && $run prepare-time 3 4320 0 0 261120 $prepare > "$out/prepare-$variant.tsv" &&
    $run prepare-time 3 2000 2 0 261120 $prepare >> "$out/prepare-$variant.tsv"; then
    measured+=("$variant")
  else
    echo "$variant failed to measure with status $?" | tee -a "$summary"
    continue
  fi
  for file in "$FIXTURES"/prepare/photo-4032x3024-progressive.jpg "$FIXTURES"/prepare/photo-4320x4320.jpg "$FIXTURES"/prepare/photo-4320x4320.png; do
    /usr/bin/time -o "$out/rss.txt" -f "%M" $run prepare-time 1 4320 0 0 261120 "$file" > /dev/null || true
    printf '%s\t%s\t%s\n' "$variant" "$(basename "$file")" "$(tail -1 "$out/rss.txt")" >> "$out/memory.tsv"
  done
done

{
  echo "### $arch: limits of the LFI host and of wasm2c"
  echo '```'
  for variant in lfi-O2 wasm2c-gcc-O2; do
    run=$(runner "$variant")
    echo "$variant: a loop without end, deadline 50 ms"
    SANDBOX_DEADLINE_MS=50 $run spin 5 2>&1 || true
    echo "$variant: unbounded recursion"
    $run tree 100000000 "" 2>&1 || true
    echo "$variant: 8 decodes at once"
    $run concurrent 8 "$FIXTURES"/prepare/photo-4320x4320.jpg 2>&1 || true
    echo "$variant: a 4320x4320 JPEG decoded within 16 MiB"
    SANDBOX_MEMORY_MB=16 $run time 1 16384 "$FIXTURES"/prepare/photo-4320x4320.jpg 2>&1 || true
  done
  echo '```'
} | tee -a "$summary"

python3 -I .github/scripts/lfi-report.py "$arch" "$out" "${measured[@]}" | tee -a "$summary"
