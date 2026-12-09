#!/usr/bin/env bash

set -euo pipefail

command=$1
shift
root=$PWD
work=dist-newstyle/speed-review
here=.github/scripts/speed-review
jpeg=jpeg-turbo/cbits
package=JuicyPixels-sandbox
frames=d62a5377f26a74f7c925c31ca76a7f15cbbbc872
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
jobs=${JOBS:-$(getconf _NPROCESSORS_ONLN)}
fixtures=https://raw.githubusercontent.com/simplex-chat/simplex-chat/8f5dfa3d4e305ec73d55c864c98f01f5db9967ba/tests/fixtures
testimages=$jpeg/mozjpeg/testimages
failed=0

mozjpeg_sources() {
  sed "s|^$jpeg/mozjpeg/|$1/|" $package/guest/mozjpeg.txt
}

prepare_work() {
  rm -rf "$work"
  mkdir -p "$work/config" "$work/photos" "$work/out"
  grep -vx '#define WITH_SIMD 1' $jpeg/jconfigint.h > "$work/config/jconfigint.h"
  [ "$(($(wc -l < $jpeg/jconfigint.h) - $(wc -l < "$work/config/jconfigint.h")))" = 1 ]
  git fetch --quiet --depth=1 origin $frames
}

prepare_sources() {
  local file
  mkdir -p "$work/patched/mozjpeg" "$work/frames-simd"
  cp $jpeg/mozjpeg/*.c $jpeg/mozjpeg/*.h "$work/patched/mozjpeg/"
  cp -R $jpeg/wrapper "$work/patched/"
  for file in $package/guest/mozjpeg/*.patch; do
    patch -s -F 0 -p1 -d "$work/patched/mozjpeg" < "$file"
  done
  git show $frames:$jpeg/simd/wasm/jsimd.c > "$work/frames-simd/jsimd.c"
  git show $frames:$jpeg/simd/wasm/jcphuff-wasm.c > "$work/frames-simd/jcphuff-wasm.c"
}

download() {
  local name=$1 sha256=$2
  curl -fsSL -o "$work/photos/$name" "$fixtures/$name"
  python3 -I -c 'import hashlib, sys; sys.exit(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest() != sys.argv[2])' "$work/photos/$name" "$sha256"
}

build_native() {
  local name=$1 dir=$2
  ${CC:-gcc} -O2 -ffp-contract=off -DBMP_SUPPORTED -DPPM_SUPPORTED -I "$work/config" -I $jpeg -I "$dir" $(mozjpeg_sources "$dir") $jpeg/encode.c \
    $here/speed-diff.c -lm -o "$work/$name"
}

build_wasm() {
  local name=$1 dir=$2
  shift 2
  "$WASI_SDK/bin/clang" --target=wasm32-wasip1 --sysroot="$WASI_SDK/share/wasi-sysroot" -O2 -msimd128 -DBMP_SUPPORTED -DPPM_SUPPORTED -DNO_GETENV \
    -DNO_PUTENV -I $here/wasm -I $jpeg -I "$dir" $(mozjpeg_sources "$dir") $jpeg/encode.c "$@" $here/speed-diff.c -Wl,-z,stack-size=1048576 \
    -o "$work/$name"
}

photos() {
  "$work/native-ref" ppm "$work/photos/test.jpg" "$work/photos/test.ppm"
  cp $testimages/testorig.ppm $testimages/monkey16.ppm "$work/photos/"
}

photo_arguments() {
  local prefix=$1 photo
  for photo in test.ppm testorig.ppm monkey16.ppm; do
    printf '%s\n' "$prefix$work/photos/$photo"
  done
}

runner() {
  local variant=$1
  shift
  case $variant in
    *.wasm) "$WASMTIME" run --dir "$root::/w" "$work/$variant" "$@" ;;
    *) "$work/$variant" "$@" ;;
  esac
}

prefix_of() {
  case $1 in
    *.wasm) echo /w/ ;;
    *) echo ;;
  esac
}

run_range() {
  local variant=$1 start=$2 count=$3 size k from n pids=()
  size=$(((count + jobs - 1) / jobs))
  for ((k = 0; k < jobs; k++)); do
    from=$((start + k * size))
    n=$((start + count - from < size ? start + count - from : size))
    if [ $n -le 0 ]; then
      : > "$work/out/$variant.$k"
      continue
    fi
    runner "$variant" encode $from $n $(photo_arguments "$(prefix_of "$variant")") > "$work/out/$variant.$k" 2> "$work/out/$variant.$k.err" &
    pids+=($!)
  done
  for k in "${pids[@]}"; do
    wait "$k" || failed=1
  done
  for ((k = 0; k < jobs; k++)); do
    cat "$work/out/$variant.$k"
  done > "$work/out/$variant.txt"
  cat "$work/out/$variant".*.err
}

compare() {
  local reference=$1 variant=$2 file=$3
  if cmp -s "$work/out/$reference.$file" "$work/out/$variant.$file"; then
    echo "- $variant: $(wc -l < "$work/out/$variant.$file") lines of $file identical to $reference" | tee -a "$summary"
  else
    {
      echo "- $variant: $file differs from $reference"
      echo '```'
      diff "$work/out/$reference.$file" "$work/out/$variant.$file" | head -60 || true
      echo '```'
    } | tee -a "$summary"
    failed=1
  fi
}

statistics() {
  awk '{ cases++; mode[$2]++; if ($7 == "error") errors++; else bytes += $7; quality[$3 > 95 ? "96-100" : $3 >= 65 ? "65-95" : $3 == 20 ? "20" : "other"]++;
         side = $4 > $5 ? $4 : $5; size[side <= 24 ? "1-24" : side <= 72 ? "25-72" : side <= 200 ? "73-200" : "201+"]++ }
       END { printf "- %d encodes compared per variant, %d errors, %d bytes of output; by mode (0 pipeline 4:2:0, 1 with ICC, 2 4:4:4, 3 4:2:2, 4 grey):", cases, errors, bytes;
             for (m in mode) printf " %s=%d", m, mode[m]; printf "; by quality:"; for (q in quality) printf " %s=%d", q, quality[q];
             printf "; by longer side:"; for (s in size) printf " %s=%d", s, size[s]; printf "\n" }' "$1"
}

encode() {
  local start=$1 count=$2 extra=$3 variant
  prepare_work
  prepare_sources
  download test.jpg 8889b4f251094801ab9ecb4eabea123250b4514f68366d8cc7546607162a6361
  build_native native-ref $jpeg/mozjpeg
  build_native native-patched "$work/patched/mozjpeg"
  build_wasm patched.wasm "$work/patched/mozjpeg" $jpeg/simd/wasm/*.c
  build_wasm frames.wasm $jpeg/mozjpeg "$work/frames-simd/jsimd.c" "$work/frames-simd/jcphuff-wasm.c"
  photos
  "$WASMTIME" --version
  echo "### Encodes $start to $((start + count - 1)) on $(uname -m)" | tee -a "$summary"
  for variant in native-ref native-patched patched.wasm frames.wasm; do
    run_range $variant "$start" "$count"
  done
  statistics "$work/out/native-ref.txt" | tee -a "$summary"
  for variant in native-patched patched.wasm frames.wasm; do
    compare native-ref $variant txt
    breakdown native-ref $variant txt
  done
  compare frames.wasm patched.wasm txt
  breakdown frames.wasm patched.wasm txt
  if [ "$extra" = 1 ]; then
    echo "### Large pictures, unit checks of the SIMD functions" | tee -a "$summary"
    for variant in native-ref native-patched patched.wasm frames.wasm; do
      runner $variant large $(photo_arguments "$(prefix_of $variant)") > "$work/out/$variant.large" || failed=1
    done
    statistics "$work/out/native-ref.large" | tee -a "$summary"
    for variant in native-patched patched.wasm frames.wasm; do
      compare native-ref $variant large
    done
    runner patched.wasm units 2000000 | tee -a "$summary" || failed=1
  fi
  exit $failed
}

compare_prepared() {
  local index=$1 settings=$2 reference=$3 exe=$4 file dir=$work/prepared/$1
  if diff -rq "$dir/$reference" "$dir/$exe" > "$dir/$reference-$exe.diff"; then
    echo "- settings $settings: $exe identical to $reference for $(ls "$dir/$reference" | wc -l) inputs" | tee -a "$summary"
  else
    {
      echo "- settings $settings: $exe differs from $reference for $(wc -l < "$dir/$reference-$exe.diff") inputs"
      echo '```'
      sed -n 's|^Files .*/\([^/]*\) and .* differ$|\1|p' "$dir/$reference-$exe.diff" | head -20 | while read -r file; do
        echo "$file: $reference $(head -1 "$dir/$reference/$file"), $exe $(head -1 "$dir/$exe/$file")"
      done
      head -20 "$dir/$reference-$exe.diff"
      echo '```'
    } | tee -a "$summary"
    failed=1
  fi
}

build_neon() {
  ${CC:-gcc} -O2 -ffp-contract=off -DNEON_INTRINSICS -DSPEED_DIFF_UNITS -DBMP_SUPPORTED -DPPM_SUPPORTED -I $jpeg -I $jpeg/mozjpeg \
    $(mozjpeg_sources $jpeg/mozjpeg) $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p") \
    $jpeg/encode.c $here/speed-diff.c -lm -o "$work/native-neon"
  printf '#!/bin/sh\nJSIMD_FORCENONE=1 exec "%s" "$@"\n' "$root/$work/native-neon" > "$work/native-neon-c"
  chmod +x "$work/native-neon-c"
}

breakdown() {
  diff "$work/out/$1.$3" "$work/out/$2.$3" | awk '/^>/ { print "mode " $3 ", content " $7 }' | sort | uniq -c | sed 's/^/  /' | tee -a "$summary" || true
}

neon() {
  local start=$1 count=$2 variant
  prepare_work
  download test.jpg 8889b4f251094801ab9ecb4eabea123250b4514f68366d8cc7546607162a6361
  build_native native-ref $jpeg/mozjpeg
  build_neon
  photos
  echo "### Encodes $start to $((start + count - 1)) with the Neon code of master's native aarch64 build" | tee -a "$summary"
  for variant in native-ref native-neon native-neon-c; do
    run_range $variant "$start" "$count"
  done
  statistics "$work/out/native-ref.txt" | tee -a "$summary"
  for variant in native-neon native-neon-c; do
    compare native-ref $variant txt
    breakdown native-ref $variant txt
  done
  for variant in native-ref native-neon native-neon-c; do
    runner $variant large $(photo_arguments "") > "$work/out/$variant.large" || failed=1
  done
  for variant in native-neon native-neon-c; do
    compare native-ref $variant large
  done
  echo "### Neon functions of master's native aarch64 build against the C code" | tee -a "$summary"
  "$work/native-neon" units 2000000 | tee -a "$summary" || true
  neon_functions
  exit $failed
}

neon_functions() {
  local neon=$jpeg/mozjpeg/simd/arm/aarch64/jsimd.c function source objects=$root/$work/neon-obj
  local functions=(rgb_ycc h2v2_downsample h2v1_downsample convsamp fdct_islow quantize huff_encode_one_block encode_mcu_AC_first_prepare
    encode_mcu_AC_refine_prepare)
  { diff "$work/out/native-ref.txt" "$work/out/native-neon.txt" || true; } | awk '/^>/ { print $2 }' > "$work/out/neon-cases"
  if [ ! -s "$work/out/neon-cases" ]; then
    return
  fi
  mkdir -p "$objects"
  for source in $(mozjpeg_sources $jpeg/mozjpeg) $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p" | grep -vx "$neon") \
    $jpeg/encode.c $here/speed-diff.c; do
    ${CC:-gcc} -O2 -ffp-contract=off -DNEON_INTRINSICS -DSPEED_DIFF_UNITS -DBMP_SUPPORTED -DPPM_SUPPORTED -I $jpeg -I $jpeg/mozjpeg -c "$source" \
      -o "$objects/$(basename "${source%.c}").o"
  done
  "$work/native-ref" list "$work/out/neon-cases" $(photo_arguments "") > "$work/out/neon-ref.cases"
  echo "### Master's Neon encoder with one Neon function at a time replaced by the C code, on the $(wc -l < "$work/out/neon-cases") differing encodes" | tee -a "$summary"
  for function in "${functions[@]}"; do
    mkdir -p "$work/neon-$function"
    ${CC:-gcc} -O2 -ffp-contract=off -DNEON_INTRINSICS -Djsimd_can_$function=speed_diff_replaced -I $jpeg -I $jpeg/mozjpeg -c $neon \
      -o "$work/neon-$function/jsimd.o"
    printf 'int jsimd_can_%s(void)\n{\n  return 0;\n}\n' "$function" > "$work/neon-$function/stub.c"
    ${CC:-gcc} -O2 "$objects"/*.o "$work/neon-$function/jsimd.o" "$work/neon-$function/stub.c" -lm -o "$work/neon-$function/speed-diff"
    "$work/neon-$function/speed-diff" list "$work/out/neon-cases" $(photo_arguments "") > "$work/out/neon-$function.cases"
    echo "- without the Neon $function: $(diff "$work/out/neon-ref.cases" "$work/out/neon-$function.cases" | grep -c '^>' || true) of $(wc -l < "$work/out/neon-cases") encodes still differ from the C code" | tee -a "$summary"
  done
}

units() {
  prepare_work
  prepare_sources
  build_wasm patched.wasm "$work/patched/mozjpeg" $jpeg/simd/wasm/*.c
  echo "### SIMD functions of the module against the C code" | tee -a "$summary"
  runner patched.wasm units 4000000 | tee -a "$summary" || failed=1
  exit $failed
}

bench_build() {
  local platform=$1 config=$2 target=$3 name=${2%%|*}
  BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "$config"
  mv "dist-newstyle/sandbox-measure/native-$name.exe" "$work/bench/native-$target.exe"
  mv "dist-newstyle/sandbox-measure/sandbox-$name.exe" "$work/bench/sandbox-$target.exe"
}

pipeline() {
  local platform=$1 config=$2 images=${IMAGES:-160} settings index exe file arm=false pids=() k
  local configs=("4320 0 0 261120" "4320 0 4 14000" "2000 2 0 261120" "4320 1 0 261120" "4320 0 0 5000000" "1920 0 1 60000" "640 2 2 261120"
    "4320 0 5 50000" "320 3 0 8000" "4320 0 6 400000")
  local exes=(native sandbox native-tree)
  case $(uname -m) in
    aarch64 | arm*) arm=true ;;
  esac
  prepare_work
  mkdir -p "$work/bench" "$work/inputs"
  download test.jpg 8889b4f251094801ab9ecb4eabea123250b4514f68366d8cc7546607162a6361
  download logo-large-rgba.png 4b151045c493d7d9744227d56a4199f0a627d3c45cf84694394789e07e0b62ec
  build_native native-ref $jpeg/mozjpeg
  photos
  bench_build "$platform" "$config" tree
  git show $frames:$package/guest/prepare.c > $package/guest/prepare.c
  bench_build "$platform" "$config" frames
  git checkout -- $package/guest/prepare.c
  mv "$work/bench/native-frames.exe" "$work/bench/native.exe"
  mv "$work/bench/sandbox-tree.exe" "$work/bench/sandbox.exe"
  "$work/native-ref" images "$work/inputs" 0 "$images" $(photo_arguments "")
  cp "$work/photos/test.jpg" "$work/photos/logo-large-rgba.png" $testimages/*.jpg $testimages/*.bmp JuicyPixels-spng/cbits/libspng/tests/images/*.png \
    "$work/inputs/"
  if [ "$arm" = true ]; then
    exes+=(native-c)
  fi
  echo "### Prepared pictures on $platform: $(ls "$work/inputs" | wc -l) inputs, ${#configs[@]} settings" | tee -a "$summary"
  for index in "${!configs[@]}"; do
    settings=${configs[$index]}
    pids=()
    for exe in "${exes[@]}"; do
      mkdir -p "$work/prepared/$index/$exe"
      (
        case $exe in
          native-c) export JSIMD_FORCENONE=1 binary=native ;;
          *) binary=$exe ;;
        esac
        find "$work/inputs" -type f -print0 | sort -z | xargs -0 -n 64 env SANDBOX_MEMORY_MB=1024 "$work/bench/$binary.exe" prepare-check \
          "$work/prepared/$index/$exe" $settings
      ) &
      pids+=($!)
    done
    for k in "${pids[@]}"; do
      wait "$k" || failed=1
    done
    for exe in "${exes[@]:1}"; do
      compare_prepared "$index" "$settings" native "$exe"
    done
    if [ "$arm" = true ]; then
      compare_prepared "$index" "$settings" native-c sandbox
    fi
    for file in "$work/prepared/$index/native"/*.out; do
      head -n 1 "$file" | cut -d ' ' -f 1-2
    done | sort | uniq -c | tr -s ' \n' ' ' | sed 's/^/  native statuses (ok 1 JPEG, ok 2 PNG):/' | tee -a "$summary"
    echo | tee -a "$summary"
  done
  exit $failed
}

case $command in
  encode) encode "$@" ;;
  neon) neon "$@" ;;
  units) units ;;
  pipeline) pipeline "$@" ;;
  *)
    echo "usage: $0 encode START COUNT EXTRA | neon START COUNT | pipeline PLATFORM CONFIG" >&2
    exit 2
    ;;
esac
