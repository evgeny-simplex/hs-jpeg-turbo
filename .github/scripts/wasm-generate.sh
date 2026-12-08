#!/usr/bin/env bash

set -euo pipefail

package=JuicyPixels-sandbox
gen=$package/cbits
work=${1:-dist-newstyle/wasm}
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
webp=$package/guest/libwebp
spng=JuicyPixels-spng/cbits
jpeg=jpeg-turbo/cbits
patched=$work/jpeg-turbo
stb=$work/stb
tiff=$package/guest/libtiff
zlib=$package/guest/zlib
skcms=$package/guest/skcms
cc="$WASI_SDK/bin/clang --target=wasm32-wasip1 --sysroot=$WASI_SDK/share/wasi-sysroot -O2 -msimd128"
link="-mexec-model=reactor -Wl,--import-memory -Wl,--stack-first -Wl,-z,stack-size=1048576"
webp_flags="-DNDEBUG -D__SSE__ -D__SSE2__ -I $EMSCRIPTEN_COMPAT -I $webp"
spng_flags="-DSPNG_STATIC -DSPNG_USE_MINIZ -DMINIZ_NO_STDIO -DMINIZ_NO_TIME -DMINIZ_NO_ARCHIVE_APIS -I $spng -I $spng/libspng/spng -I $spng/miniz"
jpeg_flags="-DBMP_SUPPORTED -DPPM_SUPPORTED -DNO_GETENV -DNO_PUTENV -I $jpeg -I $patched/mozjpeg"
tiff_flags="-I $tiff/libtiff -I $zlib -I $jpeg -I $patched/mozjpeg"
skcms_flags="-DNDEBUG -DSKCMS_HAS_MUSTTAIL=0 -fno-exceptions -fno-rtti -I $skcms"

webp_sources() {
  grep -v "^$webp/src/dsp/cpu\.c$" $package/guest/libwebp.txt
  echo $package/guest/cpu.c $package/guest/webp.c $package/guest/frames.c
}

spng_sources() {
  cat $package/guest/libspng.txt
  echo $package/guest/decode.c $package/guest/png.c
}

jpeg_sources() {
  sed "s|^$jpeg/|$patched/|" $package/guest/mozjpeg.txt
  echo $package/guest/jpeg.c $jpeg/encode.c $jpeg/simd/wasm/*.c
}

patch_mozjpeg() {
  local file
  mkdir -p "$patched/mozjpeg"
  cp $jpeg/mozjpeg/*.c $jpeg/mozjpeg/*.h "$patched/mozjpeg/"
  cp -R $jpeg/wrapper "$patched/"
  for file in $package/guest/mozjpeg/*.patch; do
    patch -s -F 0 -p1 -d "$patched/mozjpeg" < "$file"
  done
}

patch_stb() {
  local file
  mkdir -p "$stb"
  cp $package/guest/stb/stb_image_resize.h "$stb/"
  for file in $package/guest/stb/*.patch; do
    patch -s -F 0 -p1 -d "$stb" < "$file"
  done
}

tiff_sources() {
  cat $package/guest/libtiff.txt
  echo $package/guest/tiff.c
}

compile() {
  local flags=$1 source object
  shift
  for source in "$@"; do
    object=$work/obj/${source%.*}.o
    mkdir -p "$(dirname "$object")"
    $cc $flags -I $package/guest -c "$source" -o "$object"
    echo "$object"
  done
}

rm -rf "$work" "$gen/image-wasm.c" "$gen/image-wasm.h" "$gen/wasm2c" "$gen/licenses"
mkdir -p "$work" "$gen/wasm2c/simde/wasm"
"$WASI_SDK/bin/clang" --version | sed -n 1p
"$WABT/bin/wasm2c" --version
python3 -I .github/scripts/profiles-header.py "$COMPACT_ICC_PROFILES" > $package/guest/profiles.h
patch_mozjpeg
patch_stb
{
  compile "$webp_flags" $(webp_sources)
  compile "$spng_flags" $(spng_sources)
  compile "$jpeg_flags" $(jpeg_sources)
  compile "$tiff_flags" $(tiff_sources)
  compile "-DNO_GZIP" $(cat $package/guest/zlib.txt)
  compile "$skcms_flags" $(cat $package/guest/skcms.txt)
  compile "-I $skcms" $package/guest/colour.c
  compile "-I $stb" $package/guest/stbir.c
  compile "$spng_flags $jpeg_flags -I $stb" $package/guest/prepare.c
  compile "" $package/guest/wuffs.c $package/guest/gif.c $package/guest/bmp.c $package/guest/guest.c
} > "$work/objects.txt"
echo "$(wc -l < "$work/objects.txt") objects"
$cc $(cat "$work/objects.txt") $link -o "$work/image.wasm"

"$WABT/bin/wasm2wat" --disable-annotations --generate-names "$work/image.wasm" -o "$work/image.wat"
"$WABT/bin/wat2wasm" --debug-names "$work/image.wat" -o "$work/roundtrip.wasm"
"$WABT/bin/wasm2wat" --disable-annotations --generate-names "$work/roundtrip.wasm" -o "$work/roundtrip.wat"
cmp "$work/image.wat" "$work/roundtrip.wat"
python3 -I .github/scripts/wasm-depth.py "$work/image.wat" "$work/checked.wat"
python3 -I .github/scripts/wasm-offsets.py "$work/checked.wat" | tee -a "$summary"
"$WABT/bin/wat2wasm" --debug-names "$work/checked.wat" -o "$work/checked.wasm"
"$WABT/bin/wasm-objdump" -x -j Import "$work/checked.wasm" | sed -n '/^Import\[/,$p' | tee -a "$summary"
"$WABT/bin/wasm-objdump" -x -j Import "$work/checked.wasm" | sed -n 's/^.* <- //p' | sort > "$work/imports.txt"
sort > "$work/expected-imports.txt" <<EOF
env.memory
env.read
wasi_snapshot_preview1.clock_time_get
wasi_snapshot_preview1.fd_close
wasi_snapshot_preview1.fd_seek
wasi_snapshot_preview1.fd_write
wasi_snapshot_preview1.proc_exit
EOF
diff "$work/expected-imports.txt" "$work/imports.txt"
"$WABT/bin/wasm-objdump" -x -j Export "$work/checked.wasm" | sed -n '/^Export\[/,$p' | tee -a "$summary"
"$WABT/bin/wasm2c" --module-name=image -o "$gen/image-wasm.c" "$work/checked.wasm"

cp "$WABT_SRC"/wasm2c/wasm-rt.h "$WABT_SRC"/wasm2c/wasm-rt-impl.h \
  "$WABT_SRC"/wasm2c/wasm-rt-mem-impl.c "$WABT_SRC"/wasm2c/wasm-rt-mem-impl-helper.inc "$gen/wasm2c/"
cp "$WABT_SRC"/third_party/simde/simde/*.h "$gen/wasm2c/simde/"
cp "$WABT_SRC"/third_party/simde/simde/wasm/simd128.h "$gen/wasm2c/simde/wasm/"
cp "$WABT_SRC"/third_party/simde/COPYING "$gen/wasm2c/simde/COPYING"
cp "$WABT_SRC"/LICENSE "$gen/wasm2c/LICENSE"
mkdir -p "$gen/licenses/mozjpeg" "$gen/licenses/libspng" "$gen/licenses/miniz" "$gen/licenses/libwebp" "$gen/licenses/musl" "$gen/licenses/cloudlibc" "$gen/licenses/emscripten" "$gen/licenses/wuffs" \
  "$gen/licenses/libtiff" "$gen/licenses/zlib" "$gen/licenses/skcms" "$gen/licenses/compact-icc-profiles" "$gen/licenses/stb"
cp $jpeg/mozjpeg/LICENSE.md $jpeg/mozjpeg/README.ijg "$gen/licenses/mozjpeg/"
cp $spng/libspng/LICENSE "$gen/licenses/libspng/"
cp $spng/miniz/LICENSE "$gen/licenses/miniz/"
cp $webp/COPYING $webp/PATENTS "$gen/licenses/libwebp/"
cp "$WASI_LIBC_NOTICES/musl-COPYRIGHT" "$gen/licenses/musl/COPYRIGHT"
cp "$WASI_LIBC_NOTICES/cloudlibc-LICENSE" "$gen/licenses/cloudlibc/LICENSE"
cp "$EMSCRIPTEN_COMPAT/LICENSE" "$gen/licenses/emscripten/LICENSE"
cp $package/guest/wuffs/LICENSE "$gen/licenses/wuffs/"
cp $tiff/LICENSE.md "$gen/licenses/libtiff/"
{
  echo "The notices of the libtiff files that the module compiles, in addition to LICENSE.md"
  for notice in tif_luv.c:1,23 tif_ojpeg.c:26,37 tif_hash_set.c:1,27 tif_lzw.c:1,24 tif_fax3.c:35,37; do
    echo
    echo "libtiff/${notice%%:*}:"
    sed -n "${notice#*:}p" "$tiff/libtiff/${notice%%:*}"
  done
} > "$gen/licenses/libtiff/NOTICES"
cp $zlib/LICENSE "$gen/licenses/zlib/"
cp $skcms/LICENSE "$gen/licenses/skcms/"
cp "$COMPACT_ICC_PROFILES/license" "$gen/licenses/compact-icc-profiles/"
cp $package/guest/stb/LICENSE "$gen/licenses/stb/"
{
  echo "| File | Bytes |"
  echo "|---|---|"
  for file in "$work/image.wasm" "$work/checked.wasm" "$gen/image-wasm.c" "$gen/image-wasm.h"; do
    echo "| $(basename "$file") | $(wc -c < "$file") |"
  done
} | tee -a "$summary"
