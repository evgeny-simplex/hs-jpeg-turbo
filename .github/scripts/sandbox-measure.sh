#!/usr/bin/env bash

set -euo pipefail

platform=$1
shift
out=dist-newstyle/sandbox-measure
root=$PWD
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
python=${PYTHON:-python3}
libs=${LIBS:--lpthread -lm}
measure=${MEASURE:-false}
package=JuicyPixels-sandbox
webp=$package/guest/libwebp
spng=JuicyPixels-spng/cbits
jpeg=jpeg-turbo/cbits
tiff=$package/guest/libtiff
zlib=$package/guest/zlib
skcms=$package/guest/skcms
arm=false
case $(uname -m) in
  aarch64 | arm*) arm=true ;;
esac
sandbox_flags="-DSANDBOX -ffp-contract=off -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
sandbox_sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c"
sizes="128 16 1 1x1 11x7 4096x4 4x4096 4320x2 4321x2 4320x1"
conformance=
corpus=
changed=
workloads=
calibration=
largest=
concurrent=
conformance_animations=
animations=
if [ "${BUILD_ONLY:-}" != 1 ]; then
  conformance=$(ls $jpeg/mozjpeg/testimages/*.jpg $spng/libspng/tests/images/*.png "$FIXTURES"/webp/*.webp "$FIXTURES"/generated/* "$FIXTURES"/bmp/* \
    "$FIXTURES"/tiff/* "$FIXTURES"/colour/*)
  corpus="$conformance $(ls "$FIXTURES"/workloads/*)"
  changed=$(ls $jpeg/mozjpeg/testimages/testorig.jpg $jpeg/mozjpeg/testimages/testimgari.jpg $spng/libspng/tests/images/basn6a08.png \
    $spng/libspng/tests/images/basi6a16.png "$FIXTURES"/webp/test.webp "$FIXTURES"/webp/lossless1.webp "$FIXTURES"/bmp/pal4rletrns.bmp \
    "$FIXTURES"/bmp/pal8rle.bmp "$FIXTURES"/bmp/rgb16-565.bmp "$FIXTURES"/bmp/rgba32-1.bmp "$FIXTURES"/tiff/pillow-rgb-tiff_lzw.tiff \
    "$FIXTURES"/tiff/pillow-rgba-packbits.tiff "$FIXTURES"/tiff/pillow-grey16.tiff "$FIXTURES"/tiff/pillow-palette.tiff \
    "$FIXTURES"/tiff/pillow-ycbcr.tiff "$FIXTURES"/tiff/tiffcp-rgb-tiled.tiff "$FIXTURES"/tiff/tiffcp-rgba-separate.tiff "$FIXTURES"/tiff/tiffcp-grey-lzw-predictor.tiff \
    "$FIXTURES"/tiff/pillow-rgb-tiff_adobe_deflate.tiff "$FIXTURES"/tiff/tiffcp-rgb-zip-predictor.tiff "$FIXTURES"/tiff/tiffcp-float-rgba-linear-srgb-zip-predictor.tiff \
    "$FIXTURES"/tiff/tiffcp-float16-rgb-lzw-predictor.tiff "$FIXTURES"/tiff/pillow-bilevel-tiff_ccitt.tiff "$FIXTURES"/tiff/pillow-bilevel-tiff_raw_16.tiff \
    "$FIXTURES"/tiff/tiffcp-bilevel-g3-2d-fill.tiff "$FIXTURES"/tiff/tiffcp-bilevel-g4.tiff "$FIXTURES"/tiff/codec-next-2bit.tiff "$FIXTURES"/tiff/codec-sgilog-logl-float.tiff \
    "$FIXTURES"/tiff/codec-sgilog24-logluv-float.tiff "$FIXTURES"/tiff/logluv-3c-16b.tiff)
  conformance_animations=$(ls "$FIXTURES"/gif-suite/* "$FIXTURES"/generated/webp-animation-* "$FIXTURES"/bmp/* "$FIXTURES"/tiff/*)
  animations="$conformance_animations $(ls "$FIXTURES"/animations/*)"
  workloads=$(ls "$FIXTURES"/workloads/*)
  calibration=$(ls "$FIXTURES"/calibration/*)
  largest=$(ls "$FIXTURES"/largest/*)
  concurrent=$(ls $jpeg/mozjpeg/testimages/testorig.jpg "$FIXTURES"/workloads/photo-1280x720.jpg "$FIXTURES"/workloads/photo-2560x1440.jpg \
    "$FIXTURES"/largest/largest-16384x16384.jpg "$FIXTURES"/largest/lossy-8192x8192.webp "$FIXTURES"/largest/paeth-4096x4096-rgba16.png)
fi

jpeg_native() {
  local arch=$1
  cat $package/guest/mozjpeg.txt
  case $arch in
    aarch64) sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p" ;;
    arm) echo $jpeg/mozjpeg/simd/arm/aarch32/jsimd.c ;;
  esac
}

jpeg_neon() {
  sed -n '/^library neon/,/^$/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p"
}

build() {
  local name=$1 command=$2 variant=$3 arch
  arch=$($command -dumpmachine | cut -d- -f1)
  case $arch in
    arm64) arch=aarch64 ;;
    arm*) arch=arm ;;
  esac
  if [ "$variant" = native ]; then
    local jpeg_sources png_sources webp_sources neon_sources tiff_sources zlib_sources skcms_sources
    jpeg_sources=$(jpeg_native $arch | sed "s|^|$root/|")
    neon_sources=$(jpeg_neon | sed "s|^|$root/|")
    png_sources=$(sed "s|^|$root/|" $package/guest/libspng.txt)
    webp_sources=$(sed "s|^|$root/|" $package/guest/libwebp.txt)
    tiff_sources=$(sed "s|^|$root/|" $package/guest/libtiff.txt)
    zlib_sources=$(sed "s|^|$root/|" $package/guest/zlib.txt)
    skcms_sources=$(sed "s|^|$root/|" $package/guest/skcms.txt)
    mkdir -p "$out/obj-jpeg" "$out/obj-png" "$out/obj-webp" "$out/obj-wuffs" "$out/obj-tiff" "$out/obj-zlib" "$out/obj-skcms" "$out/obj-prepare"
    (cd "$out/obj-jpeg" && $command -DBMP_SUPPORTED -DPPM_SUPPORTED $([ $arch = x86_64 ] || echo -DNEON_INTRINSICS) -iquote "$root/$package/guest" \
      -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" -c $jpeg_sources "$root/$package/guest/jpeg.c" "$root/$jpeg/encode.c") &
    if [ $arch = arm ]; then
      mkdir -p "$out/obj-neon"
      (cd "$out/obj-neon" && $command -mfpu=neon -DNEON_INTRINSICS -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" -c $neon_sources) &
    fi
    (cd "$out/obj-png" && $command -DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -iquote "$root/$package/guest" \
      -I "$root/$spng" -I "$root/$spng/libspng/spng" -I "$root/$spng/miniz" -c $png_sources "$root/$package/guest/decode.c" "$root/$package/guest/png.c") &
    (cd "$out/obj-webp" && $command -DWEBP_USE_THREAD -DNDEBUG -iquote "$root/$package/guest" -I "$root/$webp" -c $webp_sources "$root/$package/guest/webp.c" \
      "$root/$package/guest/frames.c") &
    (cd "$out/obj-wuffs" && $command -iquote "$root/$package/guest" -c "$root/$package/guest/wuffs.c" "$root/$package/guest/gif.c" "$root/$package/guest/bmp.c") &
    (cd "$out/obj-tiff" && $command -ffp-contract=off -iquote "$root/$package/guest" -I "$root/$tiff/libtiff" -I "$root/$zlib" -I "$root/$jpeg" -I "$root/$jpeg/mozjpeg" \
      -c $tiff_sources "$root/$package/guest/tiff.c") &
    (cd "$out/obj-zlib" && $command -DNO_GZIP -c $zlib_sources) &
    (cd "$out/obj-prepare" && $command -ffp-contract=off -DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS \
      -iquote "$root/$package/guest" -I "$root/$package/guest/stb" -I "$root/$spng" -I "$root/$spng/libspng/spng" -I "$root/$spng/miniz" -I "$root/$jpeg" \
      -I "$root/$jpeg/mozjpeg" -c "$root/$package/guest/prepare.c" "$root/$package/guest/stbir.c") &
    (cd "$out/obj-skcms" && $command -ffp-contract=off -fno-exceptions -fno-rtti -fno-threadsafe-statics -DNDEBUG -DSKCMS_HAS_MUSTTAIL=0 -DSKCMS_FORCE_BASELINE \
      -DSKCMS_DISABLE_HSW -DSKCMS_DISABLE_SKX -c $skcms_sources && $command -ffp-contract=off -iquote "$root/$package/guest" -I "$root/$skcms" \
      -c "$root/$package/guest/colour.c") &
    wait
    $command -iquote $package/guest -I $package/cbits "$out"/obj-*/*.o $package/cbits/clock.c .github/scripts/sandbox-bench.c $libs -o "$out/$name.exe"
    rm -rf "$out"/obj-*
  else
    if echo 'int f(void) { return 0; }' | $command -fstack-usage -x c -c - -o "$out/$name-probe.o" 2> /dev/null; then
      $command $sandbox_flags -fstack-usage -c $package/cbits/module.c -o "$out/$name-module.o"
    elif ! $command $sandbox_flags -Wframe-larger-than=256 -c $package/cbits/module.c -o "$out/$name-module.o" 2> "$out/$name-module.frames"; then
      cat "$out/$name-module.frames" >&2
      exit 1
    fi
    $command $sandbox_flags $sandbox_sources "$out/$name-module.o" .github/scripts/sandbox-bench.c $libs -o "$out/$name.exe"
    rm -f "$out/$name-module.o" "$out/$name-probe.o" "$out/$name-probe.su"
  fi
}

expect() {
  "$@" || echo "$platform: $*" >> "$out/failures.txt"
}

stack_bound() {
  local name=$1
  $python -I - "$platform, $name" "$out/sandbox-$name-module" <<'PY'
import os
import re
import sys

WORKER_STACK, CALLER_STACK, HOST_STACK, MARGIN, DEPTH = 8 << 20, 4 << 20, 1 << 20, 1 << 20, 128
title, base = sys.argv[1:]
frames = []
if os.path.exists(base + ".su"):
    source = "-fstack-usage"
    for line in open(base + ".su"):
        where, size, qualifier = line.rstrip("\n").rsplit("\t", 2)
        frames.append((int(size), qualifier, where.rsplit(":", 1)[-1]))
else:
    source = "-Wframe-larger-than=256, which reports the frames above 256 bytes and no dynamic allocation"
    for line in open(base + ".frames"):
        match = re.search(r"stack frame size (?:of )?\(?(\d+)\)?.* in (?:function )?'([^']+)'", line)
        if match:
            frames.append((int(match.group(1)), "static", match.group(2)))
largest = max(frames) if frames else (256, "static", "none above 256 bytes")
unbounded = [f for f in frames if f[1] == "dynamic"]
bound = (DEPTH + 1) * largest[0] + HOST_STACK
print(f"- native stack of the module, {title}, by {source}: largest frame {largest[0]} bytes ({largest[2]}, {largest[1]}) of {len(frames)} functions; "
      f"{DEPTH + 1} such frames and 1 MiB for the host take {bound / 1048576:.2f} MiB, with a margin of 1 MiB within the {CALLER_STACK >> 20} MiB "
      f"that a call needs left on the calling thread's stack, else it runs on a worker with {WORKER_STACK >> 20} MiB; {len(unbounded)} unbounded frames")
sys.exit(1 if unbounded or bound + MARGIN > CALLER_STACK else 0)
PY
  local status=$?
  rm -f "$out/sandbox-$name-module.su" "$out/sandbox-$name-module.frames"
  return $status
}

listed() {
  grep -vxFf "$1" "$2"
  [ $? = 1 ]
}

in_batches() {
  local files=$1
  shift
  printf '%s\0' $files | xargs -0 -n 256 "$@"
}

check() {
  local variant=$1 name=$2 size
  for size in 16384 64; do
    mkdir -p "$out/check-$variant-$name-$size"
    in_batches "$corpus $calibration" "$out/$variant-$name.exe" check "$out/check-$variant-$name-$size" $size
    in_batches "$animations" "$out/$variant-$name.exe" frames "$out/check-$variant-$name-$size" $size
  done
  "$out/$variant-$name.exe" check-changed "$out/check-$variant-$name-16384" 16384 $changed
  for size in $sizes; do
    mkdir -p "$out/check-$variant-$name-$size"
    in_batches "$conformance" "$out/$variant-$name.exe" check "$out/check-$variant-$name-$size" $size
    in_batches "$conformance_animations" "$out/$variant-$name.exe" frames "$out/check-$variant-$name-$size" $size
  done
  if [ $variant = sandbox ] || [ "$measure" = true ]; then
    mkdir -p "$out/check-$variant-$name-4320"
    "$out/$variant-$name.exe" check "$out/check-$variant-$name-4320" 4320 $largest
  fi
  if [ $variant = sandbox ]; then
    mkdir -p "$out/check-sandbox-$name-2000"
    for request in "4320 0 0 261120" "4320 0 4 14000" "4320 1 4 12500" "2000 2 0 261120" "2000 2 4 14000"; do
      SANDBOX_MEMORY_MB=512 "$out/sandbox-$name.exe" prepare-check "$out/check-sandbox-$name-${request%% *}" $request "$FIXTURES"/prepare/*
    done
  fi
}

check_jpeg_c_paths() {
  local name=$1 size
  for size in 16384 128 64 16; do
    mkdir -p "$out/check-native-c-$name-$size"
    JSIMD_FORCENONE=1 "$out/native-$name.exe" check "$out/check-native-c-$name-$size" $size $(printf '%s\n' $conformance | grep '\.jpg$')
  done
  JSIMD_FORCENONE=1 "$out/native-$name.exe" check-changed "$out/check-native-c-$name-16384" 16384 $(printf '%s\n' $changed | grep '\.jpg$')
}

stops() {
  local sandbox=$out/sandbox-$1.exe photo=$FIXTURES/workloads/photo-1280x720.jpg file failure calls foreign stack
  for stack in $([ "${RUNNER_OS:-}" = Windows ] && echo 256 || echo 256 16384); do
    export SANDBOX_STACK_KB=$stack
    expect env SANDBOX_DEADLINE_MS=20 "$sandbox" spin 20
    for file in "$FIXTURES"/workloads/tall-1024x4096.jpg "$FIXTURES"/workloads/tall-1024x4096-rgba.png "$FIXTURES"/workloads/tall-lossless.webp \
      "$FIXTURES"/workloads/tall-1024x4096.bmp "$FIXTURES"/workloads/tall-1024x4096-lzw.tiff; do
      expect env SANDBOX_DEADLINE_MS=1 "$sandbox" stop 20 "$file"
    done
    expect env SANDBOX_DEADLINE_MS=100 "$sandbox" tree 30 "deadline exceeded"
    expect env SANDBOX_DEADLINE_MS=10000 "$sandbox" tree 200 "sandbox trap 10"
    expect "$sandbox" limit
    if [ "$(uname)" = Darwin ]; then
      expect env SANDBOX_DEADLINE_MS=20 "$sandbox" spin-queue
    fi
    if [ "${RUNNER_OS:-}" != Windows ]; then
      expect "$sandbox" thread $([ $stack = 256 ] && echo worker || echo caller) "$photo"
      for calls in returned running; do
        expect "$sandbox" exit $calls "$photo"
      done
      expect "$sandbox" replaced "$photo"
      for foreign in 0 1; do
        expect "$sandbox" signals 8 3000 $foreign "$photo"
      done
    fi
    if [ "$(uname)" = Linux ]; then
      for failure in limit growth; do
        expect "$sandbox" memory $failure "$FIXTURES/workloads/photo-2560x1440.jpg"
      done
    fi
  done
  export SANDBOX_STACK_KB=256
}

stacks() {
  local sandbox=$out/sandbox-$1.exe side
  {
    for side in 16384 4320; do
      SANDBOX_MEMORY_MB=1024 SANDBOX_DEADLINE_MS=60000 "$sandbox" stack $side $largest "$FIXTURES"/prepare/*
    done
    SANDBOX_MEMORY_MB=1024 SANDBOX_DEADLINE_MS=60000 "$sandbox" frames-stack 16384 "$FIXTURES"/animations/*
    for request in "4320 0 0 261120" "4320 0 4 14000" "4320 1 4 12500" "4320 0 1 261120" "4320 0 2 261120" "4320 0 0 5000000" "2000 2 0 261120" \
      "2000 2 4 14000"; do
      SANDBOX_MEMORY_MB=1024 SANDBOX_DEADLINE_MS=60000 "$sandbox" prepare-stack $request "$FIXTURES"/prepare/*
    done
  } > "$out/stack-$1.tsv"
  $python -I - "$platform, $1" "$out/stack-$1.tsv" <<'PY'
import collections
import sys

title, path = sys.argv[1:]
largest, files = collections.defaultdict(lambda: (0, "")), collections.Counter()
for line in open(path):
    name, call, status, used = line.rstrip("\n").split("\t")
    kind = call.split()[0]
    files[kind] += 1
    if int(used) > largest[kind][0]:
        largest[kind] = (int(used), f"{name}, {call}, status {status}")
print(f"- peak use of the worker's native stack of 8 MiB, from its top, by the calls into the module, measured on a painted stack, {title}: "
      + "; ".join(f"{kind} {used / 1024:.1f} KiB ({where}) of {files[kind]} calls" for kind, (used, where) in sorted(largest.items())))
PY
}

largest_statuses() {
  local sandbox=$out/sandbox-$1.exe memory file
  for memory in 512 1024; do
    for file in $largest; do
      SANDBOX_MEMORY_MB=$memory SANDBOX_DEADLINE_MS=10000 "$sandbox" count 4320 "$file" | awk -F '\t' -v memory=$memory '{ print memory "\t" $1 "\t" $7 }'
    done
  done
}

if [ "${PREBUILT:-}" = 1 ]; then
  chmod +x "$out"/*.exe
  rm -rf "$out"/check-* "$out/failures.txt"
else
  rm -rf "$out"
  mkdir -p "$out"
fi
echo "$platform"
for config in "$@"; do
  name=${config%%|*}
  command=${config#*|}
  if [ "${PREBUILT:-}" != 1 ]; then
    $command --version | head -1
    build "native-$name" "$command" native
    build "sandbox-$name" "$command" sandbox
    {
      echo "### $platform, $name \`$command\`: sizes"
      echo '```'
      ${SIZE:-size} "$out/native-$name.exe" "$out/sandbox-$name.exe" || true
      echo '```'
      echo
      expect stack_bound "$name"
      echo
    } | tee -a "$summary"
  fi
  if [ "${BUILD_ONLY:-}" = 1 ]; then
    continue
  fi

  export SANDBOX_STACK_KB=256
  check native "$name"
  if [ "$arm" = true ]; then
    check_jpeg_c_paths "$name"
  fi
  check sandbox "$name"
  {
    echo "### $platform, $name: sandbox outputs compared with the reference, the committed refusals, the native outputs, the md5s of the test data, the reference images of BMP Suite, Pillow and ImageIO, and the colour conversions of Pillow's ImageCms"
    echo
    if [ "${RUNNER_OS:-}" != Windows ]; then
      echo "- decodes and stops on a thread with a stack of $SANDBOX_STACK_KB KiB"
    fi
    if [ -n "${REFERENCE:-}" ]; then
      $python -I .github/scripts/sandbox-compare.py manifest "$out" "$name" > "$REFERENCE"
      echo "- reference outputs written: $(wc -l < "$REFERENCE")"
    else
      expect $python -I .github/scripts/sandbox-compare.py reference "$FIXTURES/reference.tsv" "$out" "$name"
    fi
    expect $python -I .github/scripts/sandbox-compare.py refusals "$out" "$name" .github/scripts/sandbox-refusals.tsv
    expect $python -I .github/scripts/sandbox-compare.py native "$out" "$name" "$(uname -m)"
    expect $python -I .github/scripts/sandbox-compare.py md5 "$out" "$name" "$FIXTURES/libwebp_tests.md5" .github/scripts/libjpeg-turbo.md5
    expect $python -I .github/scripts/sandbox-compare.py images "$out" "$name" "$FIXTURES/bmp-reference" "BMP Suite"
    expect $python -I .github/scripts/sandbox-compare.py images "$out" "$name" "$FIXTURES/tiff-reference" "Pillow 11.3.0"
    expect $python -I .github/scripts/sandbox-compare.py images "$out" "$name" "$FIXTURES/imageio-reference" "ImageIO of macOS"
    expect $python -I .github/scripts/sandbox-compare.py colours "$out" "$name" "$FIXTURES/colour-reference" "$FIXTURES/colour-profiles"
    echo
    echo "### $platform, $name: loops, recursion and decodes stopped by the deadline and the call depth; memory limits above PTRDIFF_MAX refused; on Linux, decodes stopped by the memory limit and by the data limit of the process"
    echo
    echo '```'
    stops "$name"
    echo '```'
    echo
    if [ "$measure" = true ] && [ "$config" = "$1" ]; then
      stacks "$name"
      echo
    fi
  } | tee -a "$summary"
  rm -rf "$out"/check-*
  unset SANDBOX_STACK_KB
  if [ "$measure" != true ]; then
    continue
  fi

  for variant in native sandbox; do
    SANDBOX_DEADLINE_MS=600000 "$out/$variant-$name.exe" time 9 16384 $workloads > "$out/time-$variant-$name.tsv"
    SANDBOX_DEADLINE_MS=600000 "$out/$variant-$name.exe" frames-time 5 16384 "$FIXTURES"/animations/* > "$out/frames-$variant-$name.tsv"
  done
  $python -I .github/scripts/sandbox-report.py "$platform, $name \`$command\`" "$out/time-native-$name.tsv" "$out/time-sandbox-$name.tsv" | tee -a "$summary"
  $python -I .github/scripts/sandbox-frames-report.py "$platform, $name \`$command\`" "$out/frames-native-$name.tsv" "$out/frames-sandbox-$name.tsv" | tee -a "$summary"
  for variant in native sandbox; do
    {
      SANDBOX_MEMORY_MB=512 "$out/$variant-$name.exe" prepare-time 1 4320 0 0 261120 "$FIXTURES"/prepare/*
      SANDBOX_MEMORY_MB=512 "$out/$variant-$name.exe" prepare-time 1 4320 0 4 14000 "$FIXTURES"/prepare/*
      SANDBOX_MEMORY_MB=512 "$out/$variant-$name.exe" prepare-time 1 4320 0 0 5000000 "$FIXTURES"/prepare/*4320x4320*
      SANDBOX_MEMORY_MB=512 "$out/$variant-$name.exe" prepare-time 1 2000 2 0 261120 "$FIXTURES"/prepare/*
    } > "$out/prepare-$variant-$name.tsv"
  done
  expect $python -I .github/scripts/sandbox-prepare-report.py "$platform, $name \`$command\`" "$out/prepare-native-$name.tsv" "$out/prepare-sandbox-$name.tsv" |
    tee -a "$summary"

  {
    echo "### $platform, $name: the largest picked images at the display size (4320), one decode each"
    echo
    echo '```'
    for variant in native sandbox; do
      for file in $largest; do
        echo "$variant 256 MiB $(SANDBOX_MEMORY_MB=256 SANDBOX_DEADLINE_MS=600000 "$out/$variant-$name.exe" time 1 4320 "$file" || echo "$(basename "$file") failed")"
      done
      for memory in 512 1024; do
        for file in "$FIXTURES"/largest/*progressive*; do
          echo "$variant $memory MiB $(SANDBOX_MEMORY_MB=$memory SANDBOX_DEADLINE_MS=600000 "$out/$variant-$name.exe" time 1 4320 "$file" || echo "$(basename "$file") failed")"
        done
      done
    done
    echo '```'
    echo
    echo "### $platform, $name: the largest picked images and the deadline of 10 s"
    echo
    echo '```'
    for file in $largest; do
      SANDBOX_DEADLINE_MS=10000 "$out/sandbox-$name.exe" stop 1 "$file" || true
    done
    for file in "$FIXTURES"/largest/*progressive*; do
      SANDBOX_MEMORY_MB=1024 SANDBOX_DEADLINE_MS=10000 "$out/sandbox-$name.exe" stop 1 "$file" || true
    done
    echo '```'
    echo
  } | tee -a "$summary"

  if [ "${RUNNER_OS:-}" != Windows ]; then
    {
      echo "### $platform, $name: concurrent decodes, each session open until all have decoded"
      echo
      echo '```'
      for file in $concurrent; do
        for memory in 256 512; do
          for threads in 4 8 16 32; do
            SANDBOX_MEMORY_MB=$memory "$out/sandbox-$name.exe" concurrent $threads "$file"
          done
        done
      done
      echo '```'
      echo
    } | tee -a "$summary"
    {
      echo "### $platform, $name: the linear memory grown page by page up to the limit, without a deadline"
      echo
      echo '```'
      for memory in 128 512 1024; do
        SANDBOX_MEMORY_MB=$memory "$out/sandbox-$name.exe" grow
      done
      echo '```'
      echo
    } | tee -a "$summary"
  fi
done

if [ "${COUNT:-}" = 1 ]; then
  name=${1%%|*}
  largest_statuses "$name" > "$out/largest.tsv"
  {
    echo "### $platform, $name: statuses of the largest picked images at the display size (4320) with 512 and 1024 MiB and the deadline of 10 s"
    echo
    echo '```'
    cat "$out/largest.tsv"
    echo '```'
    echo
  } | tee -a "$summary"
  expect listed .github/scripts/sandbox-largest.tsv "$out/largest.tsv"
fi

if [ -s "$out/failures.txt" ]; then
  echo "Failed checks:"
  cat "$out/failures.txt"
  exit 1
fi
