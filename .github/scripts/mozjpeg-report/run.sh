#!/usr/bin/env bash

set -euo pipefail

root=$PWD
here=$root/.github/scripts/mozjpeg-report
work=$root/dist-newstyle/mozjpeg-report
out=$work/out
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
jobs=$(getconf _NPROCESSORS_ONLN)
qualities="20 25 50 75 90"
python=$work/venv/bin/python
case $(uname -m) in
  x86_64)
    arch=x86-64
    modes="avx2 sse2"
    ;;
  *)
    arch=aarch64
    modes="neon"
    ;;
esac

say() {
  echo "$*" | tee -a "$summary" >> "$out/results.md"
}

mode_env() {
  case $1 in
    sse2) echo JSIMD_FORCESSE2=1 ;;
    c) echo JSIMD_FORCENONE=1 ;;
  esac
}

sources() {
  local master=$work/src/master
  mkdir -p "$work/src"
  git clone --quiet https://github.com/mozilla/mozjpeg "$master"
  git -C "$master" fetch --quiet origin pull/453/head:pr453
  git -C "$master" worktree add --quiet --detach "$work/src/pr453" pr453
  git -C "$master" worktree add --quiet --detach "$work/src/v4.1.5" v4.1.5
  git -C "$master" worktree add --quiet --detach "$work/src/c-dct" HEAD
  patch -s -p1 -d "$work/src/c-dct" < "$here/c-dct-for-raised-blocks.patch"
  git -C "$master" worktree add --quiet --detach "$work/src/neon-widen" HEAD
  patch -s -p1 -d "$work/src/neon-widen" < "$here/neon-widen.patch"
  git clone --quiet --depth 1 https://github.com/libjpeg-turbo/libjpeg-turbo "$work/src/libjpeg-turbo"
  say "- sources: mozjpeg master $(git -C "$master" rev-parse --short=10 HEAD) of $(git -C "$master" log -1 --format=%cs), v4.1.5 $(git -C "$work/src/v4.1.5" rev-parse --short=10 HEAD), pull request 453 head $(git -C "$work/src/pr453" rev-parse --short=10 HEAD), libjpeg-turbo main $(git -C "$work/src/libjpeg-turbo" rev-parse --short=10 HEAD) of $(git -C "$work/src/libjpeg-turbo" log -1 --format=%cs)"
  say "- compilers: $(cc --version | head -1), $(cmake --version | head -1)$(command -v nasm > /dev/null && echo ", $(nasm -v)")"
}

pick() {
  local file
  for file in "$1/$2-static" "$1/$2"; do
    if [ -f "$file" ] && [ -x "$file" ]; then
      cp "$file" "$1/$2.exe"
      return 0
    fi
  done
  echo "$1: no $2" >&2
  return 1
}

build() {
  local name=$1 src=$2 simd=$3 log=$work/build-$1.log library
  if ! cmake -S "$src" -B "$work/build/$name" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DBUILD_SHARED_LIBS=0 -DENABLE_SHARED=0 \
    -DENABLE_STATIC=1 -DWITH_SIMD=$simd -DWITH_TURBOJPEG=0 -DPNG_SUPPORTED=0 > "$log" 2>&1 ||
    ! cmake --build "$work/build/$name" --parallel "$jobs" >> "$log" 2>&1; then
    tail -n 80 "$log"
    return 1
  fi
  pick "$work/build/$name" cjpeg
  pick "$work/build/$name" djpeg
  library=$(find "$work/build/$name" -name libjpeg.a | head -n 1)
  cc -O2 -I "$work/build/$name" -I "$work/build/$name/src" -I "$src" -I "$src/src" "$here/repro.c" "$library" -lm -o "$work/build/$name/repro"
  if [ "$simd" = 1 ] && ! cc -O2 "$here/dctcheck.c" "$library" -lm -o "$work/build/$name/dctcheck" 2> "$work/dctcheck-$name.log"; then
    say "- $name: dctcheck.c does not link, as the library has no jsimd_fdct_islow() or jsimd_can_fdct_islow()"
  fi
  say "- built $name with WITH_SIMD=$simd: $(grep -m1 -i 'SIMD extensions' "$log" || echo 'no SIMD message')"
}

inputs() {
  mkdir -p "$work/inputs" "$work/png" "$work/jconfigint"
  cc -O2 "$here/gen.c" -o "$work/gen"
  "$work/gen" "$work/inputs"
  "$python" -I "$here/images.py" render text "$work/inputs/text.pgm"
  "$python" -I "$here/images.py" render drawing "$work/inputs/drawing.ppm"
  cp "$work/src/master/testimages/testorig.ppm" "$work/inputs/photo.ppm"
  grep -vx '#define WITH_SIMD 1' jpeg-turbo/cbits/jconfigint.h > "$work/jconfigint/jconfigint.h"
  cc -O2 -I "$work/jconfigint" -I jpeg-turbo/cbits -I jpeg-turbo/cbits/mozjpeg $(cat JuicyPixels-sandbox/guest/mozjpeg.txt) jpeg-turbo/cbits/encode.c \
    .github/scripts/speed-review/speed-diff.c -lm -o "$work/speed-diff"
  "$work/speed-diff" images "$work/png" 154 1 "$work/inputs/photo.ppm" "$work/inputs/photo.ppm" "$work/inputs/photo.ppm"
  "$python" -I "$here/images.py" convert "$work/png/gen-000154-c03-525x57-rgb0.png" "$work/inputs/noise.ppm"
  cp "$work"/inputs/* "$out/inputs/"
}

decode() {
  "$work/build/master-c/djpeg.exe" -outfile "${1%.jpg}.pnm" "$1"
}

encode() {
  local build=$1 mode=$2 input=$3 quality=$4 name
  name=$(basename "${input%.*}")
  if [ ! -f "$work/jpeg/$build-$mode-$name-q$quality.jpg" ]; then
    env $(mode_env "$mode") "$work/build/$build/cjpeg.exe" -quality "$quality" -outfile "$work/jpeg/$build-$mode-$name-q$quality.jpg" "$input"
  fi
  echo "$work/jpeg/$build-$mode-$name-q$quality.jpg"
}

matrix() {
  local build=$1 mode=$2 reference=$3 reference_mode=$4 input name quality simd c row stats
  say ""
  say "#### $build ($mode) against $reference ($reference_mode): cells give = for identical files, else the largest pixel difference / the number of 8x8 blocks that differ after decoding"
  say ""
  say "| input | q20 | q25 | q50 | q75 | q90 |"
  say "|---|---|---|---|---|---|"
  for input in "$work"/inputs/*; do
    name=$(basename "${input%.*}")
    row="| $name |"
    for quality in $qualities; do
      simd=$(encode "$build" "$mode" "$input" "$quality")
      c=$(encode "$reference" "$reference_mode" "$input" "$quality")
      if cmp -s "$simd" "$c"; then
        row="$row = |"
      else
        decode "$simd"
        decode "$c"
        stats=$("$python" -I "$here/images.py" compare "${c%.jpg}.pnm" "${simd%.jpg}.pnm")
        set -- $stats
        row="$row $1 / $2 |"
      fi
    done
    say "$row"
  done
}

checks() {
  local build mode
  say ""
  say "#### Forward DCT of uniform patterns, white samples at 127 to 158 and black at -128, SIMD against C in the same library"
  say ""
  say '```'
  for build in master pr453 v4.1.5 neon-widen libjpeg-turbo; do
    if [ ! -x "$work/build/$build/dctcheck" ]; then
      continue
    fi
    for mode in $modes; do
      echo "$build ($mode):" | tee -a "$summary" >> "$out/results.md"
      env $(mode_env "$mode") "$work/build/$build/dctcheck" | tee -a "$summary" >> "$out/results.md"
    done
  done
  say '```'
}

repros() {
  local build mode
  for build in master pr453 c-dct neon-widen libjpeg-turbo master-c; do
    if [ "$arch" = x86-64 ] && [ "$build" = neon-widen ]; then
      continue
    fi
    for mode in $modes c; do
      if [ "$build" = master-c ] && [ "$mode" != c ]; then
        continue
      fi
      env $(mode_env "$mode") "$work/build/$build/repro" > "$out/repro/$arch-$build-$mode.txt"
    done
  done
  say ""
  say "#### repro.c, master, $modes against the C code"
  say ""
  say '```'
  for mode in $modes; do
    diff "$out/repro/$arch-master-c-c.txt" "$out/repro/$arch-master-$mode.txt" | tee -a "$summary" >> "$out/results.md" || true
  done
  say '```'
}

visuals() {
  local name best best_quality quality stats
  for name in noise text drawing vertical-edge rows-0167; do
    for mode in $modes; do
      best=-1
      best_quality=
      for quality in $qualities; do
        if ! cmp -s "$work/jpeg/master-$mode-$name-q$quality.jpg" "$work/jpeg/master-c-c-$name-q$quality.jpg"; then
          stats=$("$python" -I "$here/images.py" compare "$work/jpeg/master-c-c-$name-q$quality.pnm" "$work/jpeg/master-$mode-$name-q$quality.pnm")
          set -- $stats
          if [ "$2" -ge "$best" ]; then
            best=$2
            best_quality=$quality
          fi
        fi
      done
      if [ -n "$best_quality" ]; then
        say "- $("$python" -I "$here/images.py" visual "$(ls "$work"/inputs/$name.*)" "$work/jpeg/master-c-c-$name-q$best_quality.pnm" \
          "$work/jpeg/master-$mode-$name-q$best_quality.pnm" "$out/visual/$arch-$mode-$name-q$best_quality" \
          "mozjpeg master, $arch $mode, $name, cjpeg -quality $best_quality")"
      else
        say "- $name: identical to the C code at every quality on $arch $mode"
      fi
    done
  done
}

rm -rf "$work"
mkdir -p "$out/inputs" "$out/repro" "$out/visual" "$work/jpeg"
python3 -m venv "$work/venv"
"$work/venv/bin/pip" install --quiet pillow==11.3.0
say "### $arch"
sources
build master-c "$work/src/master" 0
build master "$work/src/master" 1
build pr453 "$work/src/pr453" 1
build v4.1.5 "$work/src/v4.1.5" 1
build c-dct "$work/src/c-dct" 1
if [ "$arch" = aarch64 ]; then
  build neon-widen "$work/src/neon-widen" 1
fi
build libjpeg-turbo "$work/src/libjpeg-turbo" 1
inputs
matrix master c master-c c
for mode in $modes; do
  matrix master "$mode" master-c c
  matrix v4.1.5 "$mode" v4.1.5 c
  matrix pr453 "$mode" master-c c
  matrix c-dct "$mode" master-c c
  if [ "$arch" = aarch64 ]; then
    matrix neon-widen "$mode" master-c c
  fi
  matrix libjpeg-turbo "$mode" libjpeg-turbo c
done
checks
repros
visuals
