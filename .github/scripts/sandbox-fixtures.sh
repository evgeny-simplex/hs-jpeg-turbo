#!/usr/bin/env bash

set -euo pipefail

out=$1
webp=JuicyPixels-sandbox/guest/libwebp
release=libwebp-1.6.0-linux-x86-64
url=https://storage.googleapis.com/downloads.webmproject.org/releases/webp/$release.tar.gz
images=https://raw.githubusercontent.com/simplex-chat/simplex-chat/8f5dfa3d4e305ec73d55c864c98f01f5db9967ba/tests/fixtures
tmp=$RUNNER_TEMP/fixtures
testimages=jpeg-turbo/cbits/mozjpeg/testimages

rm -rf "$out" "$tmp"
mkdir -p "$out/workloads" "$out/largest" "$out/prepare" "$out/calibration" "$out/webp" "$out/generated" "$out/animations" "$out/gif-suite" "$out/bmp" "$out/bmp-reference" "$out/tiff" \
  "$out/tiff-reference" "$out/imageio-reference" "$out/colour" "$out/colour-reference" "$out/colour-profiles" "$tmp/calibration"
cp "$WEBP_TEST_DATA"/*.webp "$out/webp/"
cp JuicyPixels-sandbox/guest/libtiff/test/images/*.tif* "$out/tiff/"
for file in "$MACOS_TIFFS"/*.tiff; do
  cp "$file" "$out/tiff/macos-$(basename "$file")"
done
for file in "$MACOS_TIFFS"/*.pam; do
  cp "$file" "$out/imageio-reference/macos-$(basename "$file")"
done
python3 -I .github/scripts/tiff-codecs.py "$out/tiff"
cmake -S JuicyPixels-sandbox/guest/libtiff -B "$tmp/libtiff" -DBUILD_SHARED_LIBS=OFF -Dtiff-tests=OFF -Dtiff-contrib=OFF -Dtiff-docs=OFF -Dtiff-cxx=OFF -Djpeg=ON \
  -Dzlib=ON -Djbig=OFF -Dlerc=OFF -Dlzma=OFF -Dzstd=OFF -Dwebp=OFF -Dlibdeflate=OFF > /dev/null
cmake --build "$tmp/libtiff" --target tiffcp --parallel > /dev/null
[ "$(grep -cE '^#define (CCITT|JPEG|ZIP)_SUPPORT 1$' "$tmp/libtiff/libtiff/tiffconf.h")" = 3 ]
cp "$WEBP_TEST_DATA/libwebp_tests.md5" "$out/"
cp "$GIF_TEST_SUITE"/*.gif "$out/gif-suite/"
git clone --quiet https://github.com/jsummers/bmpsuite "$tmp/bmpsuite"
git -C "$tmp/bmpsuite" checkout --quiet 555e43af40c330249234279b6d2bc6162370a2f0
gcc -O2 "$tmp/bmpsuite/bmpsuite.c" -lm -o "$tmp/bmpsuite/bmpsuite"
(cd "$tmp/bmpsuite" && ./bmpsuite && md5sum --check --quiet checksums)
cp "$tmp/bmpsuite"/[gqb]/*.bmp "$out/bmp/"
git clone --quiet https://github.com/saucecontrol/Compact-ICC-Profiles "$tmp/compact-icc-profiles"
git -C "$tmp/compact-icc-profiles" checkout --quiet bdd84663061bc4ae95ca70decff54f581e27f702
compact=$tmp/compact-icc-profiles/profiles
cp "$compact/sRGB-v4.icc" "$compact/DisplayP3-v4.icc" "$compact/sGrey-v4.icc" "$out/colour-profiles/"
python3 -I .github/scripts/gif-workloads.py "$out/animations"
curl -fsSL -o "$tmp/$release.tar.gz" "$url"
echo "1c5ffab71efecefa0e3c23516c3a3a1dccb45cc310ae1095c6f14ae268e38067  $tmp/$release.tar.gz" | sha256sum --check
tar -xzf "$tmp/$release.tar.gz" -C "$tmp"
bin=$tmp/$release/bin
curl -fsSL -o "$tmp/test.jpg" "$images/test.jpg"
curl -fsSL -o "$tmp/logo-large-rgba.png" "$images/logo-large-rgba.png"
sha256sum "$tmp/test.jpg" "$tmp/logo-large-rgba.png"

"$bin/cwebp" -quiet -q 75 "$tmp/test.jpg" -o "$out/workloads/photo-1280x720-lossy.webp"
"$bin/cwebp" -quiet -q 75 -resize 2560 1440 "$tmp/test.jpg" -o "$out/workloads/photo-2560x1440-lossy.webp"
"$bin/cwebp" -quiet -lossless "$tmp/test.jpg" -o "$out/workloads/photo-1280x720-lossless.webp"
"$bin/cwebp" -quiet -q 75 "$tmp/logo-large-rgba.png" -o "$out/workloads/logo-1630x466-lossy-alpha.webp"
"$bin/cwebp" -quiet -lossless "$tmp/logo-large-rgba.png" -o "$out/workloads/logo-1630x466-lossless.webp"
gcc -O2 -I "$webp" -I "$webp/src" "$webp"/src/*/*.c "$webp"/sharpyuv/*.c .github/scripts/webp-encode.c -lm -o "$tmp/webp-encode.exe"
mkdir -p "$tmp/tall"
"$tmp/webp-encode.exe" "$tmp/tall"
cp "$tmp/tall/tall-lossless.webp" "$tmp/tall/tall-lossy-alpha.webp" "$out/workloads/"

python3 -m venv "$tmp/venv"
"$tmp/venv/bin/pip" install --quiet pillow==11.3.0
"$tmp/venv/bin/python" -I .github/scripts/sandbox-fixtures.py "$tmp/test.jpg" "$tmp/logo-large-rgba.png" "$testimages/test3.icc" "$tmp/bmpsuite/html" \
  "$tmp/libtiff/tools/tiffcp" "$compact" "$out" "$tmp"
"$bin/cwebp" -quiet -q 90 -m 0 "$tmp/largest-8192x8192.ppm" -o "$out/largest/lossy-8192x8192.webp"
"$bin/cwebp" -quiet -lossless -z 0 "$tmp/largest-16383x16383.ppm" -o "$out/largest/largest-16383x16383-lossless.webp"
rm "$tmp/largest-16383x16383.ppm" "$tmp/largest-8192x8192.ppm"

work=$tmp/calibration
calibration=$out/calibration
"$tmp/venv/bin/python" -I .github/scripts/sandbox-calibration.py "$work" "$calibration"
"$tmp/libtiff/tools/tiffcp" -c lzw:2 "$calibration/worst-tiff-separate-rgba16-1024x1024.tiff" "$calibration/worst-tiff-lzw-predictor-separate-rgba16-1024x1024.tiff"
"$tmp/libtiff/tools/tiffcp" -c zip:2 "$calibration/worst-tiff-separate-rgba16-1024x1024.tiff" "$calibration/worst-tiff-zip-predictor-separate-rgba16-1024x1024.tiff"
for bits in 32 16; do
  "$tmp/libtiff/tools/tiffcp" -c zip:3 "$tmp/worst-tiff-float$bits-linear-display-p3-rgba-separate-1024x1024.tiff" \
    "$calibration/worst-tiff-zip-float$bits-predictor-separate-rgba-1024x1024.tiff"
  "$tmp/libtiff/tools/tiffcp" -c lzw:3 -t -w 16 -l 16 "$calibration/worst-tiff-float$bits-linear-display-p3-rgba-1024x1024.tiff" \
    "$calibration/worst-tiff-lzw-float$bits-predictor-tiles16-rgba-1024x1024.tiff"
done
"$tmp/libtiff/tools/tiffcp" -c zip:3 "$tmp/flat-float32-linear-display-p3-rgba-2048x2048.tiff" "$calibration/worst-tiff-zip-float32-flat-linear-display-p3-rgba-2048x2048.tiff"
"$tmp/libtiff/tools/tiffcp" -c g3:2d:fill "$work/checker-4096x4096.tiff" "$calibration/worst-tiff-g3-2d-fill-checker-4096x4096.tiff"
"$tmp/libtiff/tools/tiffcp" -c g4 -r 1 "$work/column-1x16383.tiff" "$calibration/worst-tiff-g4-rows1-1x16383.tiff"
cmake -S jpeg-turbo/cbits/mozjpeg -B "$tmp/mozjpeg" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DPNG_SUPPORTED=OFF -DWITH_SIMD=0 \
  -DWITH_ARITH_ENC=1 -DWITH_ARITH_DEC=1 -DWITH_TURBOJPEG=1 > /dev/null
cmake --build "$tmp/mozjpeg" --target cjpeg-static jpegtran-static turbojpeg-static --parallel > /dev/null
cjpeg=$tmp/mozjpeg/cjpeg-static
jpegtran=$tmp/mozjpeg/jpegtran-static
gcc -O2 -I jpeg-turbo/cbits/mozjpeg .github/scripts/jpeg-fixtures.c "$tmp/mozjpeg/libturbojpeg.a" -lm -o "$tmp/jpeg-fixtures.exe"
"$tmp/jpeg-fixtures.exe" "$testimages/testorig.ppm" "$out/generated"
"$cjpeg" -revert -rgb -dct int -icc "$testimages/test1.icc" -outfile "$out/generated/libjpeg-turbo-rgb-islow.jpg" "$testimages/testorig.ppm"
"$cjpeg" -revert -sample 1x2 -dct int -outfile "$out/generated/libjpeg-turbo-440-islow.jpg" "$testimages/testorig.ppm"
"$cjpeg" -revert -gray -dct int -outfile "$out/generated/libjpeg-turbo-gray-islow.jpg" "$testimages/testorig.ppm"
"$cjpeg" -revert -sample 2x2,1x1,2x1 -outfile "$out/generated/libjpeg-turbo-unknown-sampling.jpg" "$testimages/testorig.ppm"
grep '\.jpg$' .github/scripts/libjpeg-turbo.md5 | (cd "$out/generated" && md5sum --check)
for coding in huffman arithmetic; do
  flag=
  if [ $coding = arithmetic ]; then
    flag=-arithmetic
  fi
  for size in 1024x1024 8x16384 16384x8; do
    "$cjpeg" -revert -quality 100 -sample 1x1 $flag -scans "$work/refine-3.txt" -outfile "$calibration/worst-jpeg-refine-444-$coding-$size.jpg" "$work/noise-$size.ppm"
  done
  "$jpegtran" -revert $flag -scans "$work/refine-4.txt" -outfile "$calibration/worst-jpeg-refine-cmyk-$coding-1024x1024.jpg" "$work/noise-cmyk-1024x1024.jpg"
  "$cjpeg" -revert -quality 100 -sample 1x1 $flag -scans "$work/refine-3.txt" -outfile "$calibration/worst-jpeg-refine-444-flat-$coding-1024x1024.jpg" "$work/flat-1024x1024.ppm"
  "$jpegtran" -revert $flag -scans "$work/refine-4.txt" -outfile "$calibration/worst-jpeg-refine-cmyk-flat-$coding-1024x1024.jpg" "$work/flat-cmyk-1024x1024.jpg"
  "$cjpeg" -revert -quality 100 $flag -scans "$work/scans-64-grey.txt" -outfile "$calibration/worst-jpeg-scans64-grey-$coding-1024x1024.jpg" "$work/noise-1024x1024.pgm"
done
"$cjpeg" -revert -quality 100 -restart 1B -outfile "$calibration/worst-jpeg-restart1-420-1024x1024.jpg" "$work/noise-1024x1024.ppm"
"$tmp/venv/bin/python" -I - "$calibration" <<'PY'
import itertools
import os
import struct
import sys

calibration = sys.argv[1]
layouts = {"444": (6, 3, [(530, 3, [1, 1])]), "cmyk": (5, 4, [])}
for layout, content, coding in itertools.product(layouts, ["", "flat-"], ["huffman", "arithmetic"]):
    name = f"{layout}-{content}{coding}"
    photometric, channels, extra = layouts[layout]
    with open(os.path.join(calibration, f"worst-jpeg-refine-{name}-1024x1024.jpg"), "rb") as f:
        jpeg = f.read()
    tags = sorted([(256, 4, [1024]), (257, 4, [1024]), (258, 3, [8] * channels), (259, 3, [7]), (262, 3, [photometric]), (273, 4, [8]), (277, 3, [channels]),
                   (278, 4, [1024]), (279, 4, [len(jpeg)])] + extra)
    outside = 8 + len(jpeg) + 6 + 12 * len(tags)
    entries, values = b"", b""
    for tag, kind, numbers in tags:
        data = struct.pack(f"<{len(numbers)}{'H' if kind == 3 else 'I'}", *numbers)
        entries += struct.pack("<HHI", tag, kind, len(numbers)) + (data.ljust(4, b"\0") if len(data) <= 4 else struct.pack("<I", outside + len(values)))
        values += data if len(data) > 4 else b""
    with open(os.path.join(calibration, f"worst-tiff-jpeg-refine-{name}-1024x1024.tiff"), "wb") as f:
        f.write(b"II*\0" + struct.pack("<I", 8 + len(jpeg)) + jpeg + struct.pack("<H", len(tags)) + entries + b"\0\0\0\0" + values)
PY
"$bin/cwebp" -quiet -lossless -z 9 "$work/noise-rgba-1024x1024.png" -o "$calibration/worst-webp-lossless-1024x1024.webp"
"$bin/cwebp" -quiet -q 100 -alpha_q 100 -exact "$work/noise-rgba-1024x1024.png" -o "$calibration/worst-webp-lossy-alpha-1024x1024.webp"
"$bin/cwebp" -quiet -lossless -z 9 "$work/flat-rgba-1024x1024.png" -o "$calibration/worst-webp-lossless-flat-1024x1024.webp"
"$bin/cwebp" -quiet -q 100 -alpha_q 100 -exact "$work/flat-rgba-1024x1024.png" -o "$calibration/worst-webp-lossy-alpha-flat-1024x1024.webp"
for size in 1x16383 16383x1; do
  "$bin/cwebp" -quiet -lossless -z 9 "$work/noise-rgba-$size.png" -o "$calibration/worst-webp-lossless-$size.webp"
  "$bin/cwebp" -quiet -q 100 -alpha_q 100 -exact "$work/noise-rgba-$size.png" -o "$calibration/worst-webp-lossy-alpha-$size.webp"
done
gcc -O2 -I "$webp" -I "$webp/src" "$webp"/src/*/*.c "$webp"/sharpyuv/*.c .github/scripts/webp-craft.c -lm -o "$tmp/webp-craft.exe"
"$tmp/webp-craft.exe" "$calibration/crafted-webp-huffman-2600-lossless-1024x1024.webp" lossless 1024 1024 2600 0
"$tmp/webp-craft.exe" "$calibration/crafted-webp-huffman-5679-lossless-1024x1024.webp" lossless 1024 1024 5679 0
"$tmp/webp-craft.exe" "$calibration/crafted-webp-huffman-5679-alpha-1024x1024.webp" alpha 1024 1024 5679 0
"$tmp/webp-craft.exe" "$calibration/crafted-webp-huffman-65536-lossless-1024x1024.webp" lossless 1024 1024 65536 0
"$tmp/webp-craft.exe" "$calibration/crafted-webp-chunks-1MiB-16x16.webp" lossless 16 16 0 1048576

{
  echo "### Sandbox workloads, the largest picked images, the pictures to prepare, the worst cases of each codec, the generated images and the animations"
  echo '```'
  for file in "$out"/workloads/* "$out"/largest/* "$out"/prepare/* "$out"/calibration/* "$out"/generated/* "$out"/animations/*; do
    echo "$(sha256sum "$file" | cut -c1-16) $(wc -c < "$file") $(basename "$file")"
  done
  echo '```'
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
