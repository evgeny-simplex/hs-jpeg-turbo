#!/usr/bin/env bash

set -euo pipefail

out=$1
level=$2
package=JuicyPixels-sandbox
webp=$package/guest/libwebp
spng=JuicyPixels-spng/cbits
jpeg=jpeg-turbo/cbits
tiff=$package/guest/libtiff
zlib=$package/guest/zlib
skcms=$package/guest/skcms
arch=$(uname -m)
work=$out/obj-$level
cc="$LFI_CC -$level -ffp-contract=off -I $package/guest"
webp_flags="-DNDEBUG -I $webp"
spng_flags="-DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -I $spng -I $spng/libspng/spng -I $spng/miniz"
jpeg_flags="-DBMP_SUPPORTED -DPPM_SUPPORTED -DNO_GETENV -DNO_PUTENV -I $jpeg -I $jpeg/mozjpeg"
tiff_flags="-I $tiff/libtiff -I $zlib -I $jpeg -I $jpeg/mozjpeg"
skcms_flags="-DNDEBUG -DSKCMS_HAS_MUSTTAIL=0 -DSKCMS_FORCE_BASELINE -DSKCMS_DISABLE_HSW -DSKCMS_DISABLE_SKX -fno-exceptions -fno-rtti -fno-threadsafe-statics -I $skcms"
wuffs_flags=
guest_flags="-D__builtin_wasm_memory_grow(index,delta)=((size_t)-1)"

if [ "$arch" = x86_64 ]; then
  wuffs_flags=-DWUFFS_CONFIG__AVOID_CPU_ARCH
fi

webp_sources() {
  if [ "$arch" = x86_64 ]; then
    grep -v -e "^$webp/src/dsp/cpu\.c$" -e "^$webp/src/dsp/alpha_processing_sse2\.c$" $package/guest/libwebp.txt
    echo $package/guest/cpu.c
  else
    cat $package/guest/libwebp.txt
  fi
  echo $package/guest/webp.c $package/guest/frames.c
}

jpeg_sources() {
  cat $package/guest/mozjpeg.txt
  if [ "$arch" = aarch64 ]; then
    sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p"
  fi
  echo $package/guest/jpeg.c $jpeg/encode.c
}

compile() {
  local flags=$1 source object
  shift
  for source in "$@"; do
    object=$work/${source%.*}.o
    mkdir -p "$(dirname "$object")"
    $cc $flags -c "$source" -o "$object"
    echo "$object"
  done
}

rm -rf "$work"
mkdir -p "$work"
if [ "$arch" = aarch64 ]; then
  jpeg_flags="$jpeg_flags -DNEON_INTRINSICS"
fi
{
  compile "$webp_flags" $(webp_sources)
  if [ "$arch" = x86_64 ]; then
    compile "$webp_flags -U__SSE2__" $webp/src/dsp/alpha_processing_sse2.c
  fi
  compile "$spng_flags" $(cat $package/guest/libspng.txt) $package/guest/decode.c $package/guest/png.c
  compile "$jpeg_flags" $(jpeg_sources)
  compile "$tiff_flags" $(cat $package/guest/libtiff.txt) $package/guest/tiff.c
  compile "-DNO_GZIP" $(cat $package/guest/zlib.txt)
  compile "$skcms_flags" $(cat $package/guest/skcms.txt)
  compile "-I $skcms" $package/guest/colour.c
  compile "-I $package/guest/stb" $package/guest/stbir.c
  compile "$spng_flags $jpeg_flags -I $package/guest/stb" $package/guest/prepare.c
  compile "$wuffs_flags" $package/guest/wuffs.c $package/guest/gif.c $package/guest/bmp.c
  compile "$guest_flags" $package/guest/guest.c
  compile "" .github/scripts/lfi-guest.c "$MINIALLOC/alloc.c" "$MINIALLOC/brk.c"
} > "$work/objects.txt"
boxrt=-lboxrt
if [ -n "$(find "$(dirname "$(dirname "$(readlink -f "$LFI_CC")")")" -name libboxrt_minimal.a | head -1)" ]; then
  boxrt=-lboxrt_minimal
fi
echo "$(wc -l < "$work/objects.txt") objects, $boxrt"
$cc -static-pie -o "$out/guest-$level.lfi" $(cat "$work/objects.txt") -Wl,--export-dynamic $boxrt -lm
rm -rf "$work"
