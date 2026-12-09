#!/usr/bin/env bash

set -euo pipefail

platform=$1
root=$PWD
here=$root/.github/scripts/mozjpeg-report
work=$root/dist-newstyle/mozjpeg-fix
out=$work/out/$platform
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
jobs=$(getconf _NPROCESSORS_ONLN)
qualities="20 25 50 75 90"
python=$work/venv/bin/python
cc=gcc
cflags=
ldflags=
toolchain=()
qemu=
corpus=small
case $platform in
  x86-64)
    modes="avx2 sse2"
    corpus=full
    ;;
  i386)
    modes="avx2 sse2 mmx"
    cflags=-m32
    ldflags=-m32
    corpus=full
    ;;
  aarch64)
    modes=neon
    corpus=full
    ;;
  aarch64-gas)
    modes=neon
    toolchain=(-DNEON_INTRINSICS=0)
    corpus=full
    ;;
  armv7)
    modes=neon
    cc=arm-linux-gnueabihf-gcc
    cflags="-march=armv7-a -mfpu=neon -mfloat-abi=hard"
    ldflags=-static
    toolchain=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=arm -DCMAKE_C_COMPILER=$cc)
    if ! lscpu | grep -q '32-bit'; then
      qemu=qemu-arm-static
    fi
    ;;
  ppc64le)
    modes=altivec
    cc=powerpc64le-linux-gnu-gcc
    ldflags=-static
    toolchain=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=ppc64le -DCMAKE_C_COMPILER=$cc)
    qemu=qemu-ppc64le-static
    ;;
  mips64el)
    modes=mmi
    cc=mips64el-linux-gnuabi64-gcc
    ldflags=-static
    toolchain=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=mips64el -DCMAKE_C_COMPILER=$cc)
    qemu=qemu-mips64el-static
    export QEMU_CPU=Loongson-3A1000
    ;;
  *)
    echo "unknown platform $platform" >&2
    exit 2
    ;;
esac
status=0

say() {
  echo "$*" | tee -a "$summary" >> "$out/results.md"
}

fail() {
  say "- FAILED: $*"
  status=1
}

mode_env() {
  case $1 in
    sse2) echo JSIMD_FORCESSE2=1 ;;
    mmx) echo JSIMD_FORCEMMX=1 ;;
    neon) echo JSIMD_FORCENEON=1 ;;
    altivec) echo JSIMD_FORCEALTIVEC=1 ;;
    mmi) echo JSIMD_FORCEMMI=1 ;;
    c) echo JSIMD_FORCENONE=1 ;;
  esac
}

sources() {
  local master=$work/src/master
  git clone --quiet https://github.com/mozilla/mozjpeg "$master"
  git -C "$master" worktree add --quiet --detach "$work/src/base" HEAD
  git -C "$work/src/base" apply "$here/test.patch"
  git -C "$master" worktree add --quiet --detach "$work/src/fix" HEAD
  git -C "$work/src/fix" apply "$here/test.patch"
  git -C "$work/src/fix" apply "$here/code.patch"
  say "- mozjpeg master $(git -C "$master" rev-parse --short=10 HEAD) of $(git -C "$master" log -1 --format=%cs); base = master with the new test, fix = base with the SIMD changes, c = base built with WITH_SIMD=0"
  say "- compiler: $($cc --version | head -1); $(cmake --version | head -1)$(command -v nasm > /dev/null && echo "; $(nasm -v)")"
  if [ -n "$qemu" ]; then
    say "- programs run in $($qemu --version | head -1)${QEMU_CPU:+, CPU $QEMU_CPU}"
  fi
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
  if ! CFLAGS="$cflags" LDFLAGS="$ldflags" cmake -S "$src" -B "$work/build/$name" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=0 -DENABLE_SHARED=0 -DENABLE_STATIC=1 -DWITH_SIMD=$simd -DWITH_TURBOJPEG=0 -DPNG_SUPPORTED=0 "${toolchain[@]}" > "$log" 2>&1 ||
    ! cmake --build "$work/build/$name" --parallel "$jobs" >> "$log" 2>&1; then
    tail -n 80 "$log"
    return 1
  fi
  cp "$log" "$out/"
  pick "$work/build/$name" cjpeg
  pick "$work/build/$name" djpeg
  if [ "$simd" = 1 ]; then
    library=$(find "$work/build/$name" -name libjpeg.a | head -n 1)
    $cc $cflags -O2 "$here/dctcheck.c" "$library" -lm $ldflags -o "$work/build/$name/dctcheck"
  fi
  say "- built $name with WITH_SIMD=$simd: $(grep -m1 -i 'SIMD extensions' "$log" || echo 'no SIMD message')$(grep -m1 'NEON_INTRINSICS' "$log" | sed 's/^-- / /' || true)"
}

inputs() {
  local i
  mkdir -p "$work/inputs" "$work/kodak"
  cc -O2 "$here/gen.c" -o "$work/gen"
  "$work/gen" "$work/inputs"
  "$python" -I "$here/images.py" render text "$work/inputs/text.pgm"
  "$python" -I "$here/images.py" render drawing "$work/inputs/drawing.ppm"
  cp "$work/src/master/testimages/testorig.ppm" "$work/inputs/photo.ppm"
  cp "$work/src/master/testimages/"*.bmp "$work/inputs/"
  cp "$work/src/fix/testimages/dering.ppm" "$work/inputs/"
  if [ "$corpus" = full ]; then
    for i in $(seq -w 1 24); do
      curl -fsSL --retry 3 -o "$work/kodak/kodim$i.png" "https://r0k.us/graphics/kodak/kodak/kodim$i.png"
      "$python" -I "$here/images.py" convert "$work/kodak/kodim$i.png" "$work/inputs/kodim$i.ppm"
    done
    (cd "$work/kodak" && sha256sum kodim*.png) > "$out/kodak.sha256"
  fi
  say "- inputs: $(ls "$work/inputs" | tr '\n' ' ')"
}

encode() {
  local build=$1 mode=$2 input=$3 quality=$4 file
  file=$work/jpeg/$build-$mode-$(basename "${input%.*}")-q$quality.jpg
  if [ ! -f "$file" ]; then
    env $(mode_env "$mode") "$work/build/$build/cjpeg.exe" -quality "$quality" -outfile "$file" "$input"
  fi
  echo "$file"
}

matrix() {
  local mode=$1 input name quality fix base c row cell encodes=0 fixed=0 kept=0 broken=0
  say ""
  say "#### $platform $mode: fix and base against the C code of the fix build (JSIMD_FORCENONE=1), cjpeg defaults"
  say ""
  say "= all three identical; fixed = fix equals C and base differs; kept = fix equals base and both differ from C; FAIL = fix differs from both"
  say ""
  say "| input | q20 | q25 | q50 | q75 | q90 |"
  say "|---|---|---|---|---|---|"
  for input in "$work"/inputs/*; do
    name=$(basename "${input%.*}")
    row="| $name |"
    for quality in $qualities; do
      fix=$(encode fix "$mode" "$input" "$quality")
      base=$(encode base "$mode" "$input" "$quality")
      c=$(encode fix c "$input" "$quality")
      encodes=$((encodes + 1))
      if cmp -s "$fix" "$c"; then
        if cmp -s "$base" "$c"; then
          cell="="
        else
          cell=fixed
          fixed=$((fixed + 1))
        fi
      elif cmp -s "$fix" "$base"; then
        cell=kept
        kept=$((kept + 1))
      else
        cell=FAIL
        broken=$((broken + 1))
      fi
      row="$row $cell |"
    done
    say "$row"
  done
  say ""
  say "- $platform $mode: $encodes encodes; fixed $fixed, kept $kept, FAIL $broken; every other fix output equals base and C"
  if [ "$broken" != 0 ]; then
    fail "$platform $mode: fix differs from both base and C in $broken encodes"
  fi
}

reference() {
  local input quality same=0 encodes=0 differing=
  for input in "$work"/inputs/*; do
    for quality in $qualities; do
      encodes=$((encodes + 1))
      if cmp -s "$(encode fix c "$input" "$quality")" "$(encode c c "$input" "$quality")"; then
        same=$((same + 1))
      else
        differing="$differing $(basename "${input%.*}")-q$quality"
      fi
    done
  done
  say ""
  say "- the C code of the fix build against the WITH_SIMD=0 build: $same of $encodes encodes identical${differing:+; differing:$differing}"
}

checks() {
  local build mode code
  say ""
  say "#### $platform forward DCT, SIMD against C in the same library"
  say ""
  for build in base fix; do
    for mode in $modes; do
      code=0
      env $(mode_env "$mode") "$work/build/$build/dctcheck" > "$out/dctcheck-$build-$mode.txt" || code=$?
      say "$build ($mode):"
      say '```'
      cat "$out/dctcheck-$build-$mode.txt" | tee -a "$summary" >> "$out/results.md"
      say '```'
      if [ "$code" = 2 ]; then
        fail "$build ($mode) has no SIMD forward DCT at run time"
      elif [ "$build" = fix ] && [ "$code" != 0 ]; then
        fail "fix ($mode): the SIMD forward DCT differs from the C code"
      fi
    done
  done
}

ctests() {
  local build=$1 mode=$2 filter=$3 log=$out/ctest-$1-$2${3:+-dering}.txt
  (cd "$work/build/$build" && env $(mode_env "$mode") ctest -j "$jobs" --timeout 900 ${filter:+-R "$filter"} > "$log" 2>&1) || true
  grep -E '^[[:space:]]+[0-9]+ - ' "$log" | sed 's/^[[:space:]]*[0-9]* - //' > "$log.failed" || true
  say "- ctest $build ($mode)${filter:+ -R $filter}: $(grep -m1 'tests passed' "$log" || echo 'no summary'); the dering comparison: $(grep -Eo 'dering-cmp \.* *[A-Za-z*]+' "$log" | sed 's/ \.* */ /' | tr '\n' ' ' || echo 'not run')"
  if [ -s "$log.failed" ]; then
    say '```'
    cat "$log.failed" | tee -a "$summary" >> "$out/results.md"
    say '```'
  fi
}

unit_tests() {
  local mode default
  default=${modes%% *}
  say ""
  say "#### $platform ctest"
  say ""
  ctests base "$default" ""
  ctests c c ""
  ctests fix "$default" ""
  for mode in ${modes#"$default"}; do
    ctests base "$mode" dering
    ctests fix "$mode" dering
  done
  for mode in $modes; do
    if ! grep -Eq 'dering-cmp \.* *Passed' "$out/ctest-fix-$mode"*.txt; then
      fail "fix ($mode): the dering comparison did not pass"
    fi
  done
  if ! diff <(grep -v -- '-dering' "$out/ctest-base-$default.txt.failed") "$out/ctest-fix-$default.txt.failed" > "$out/ctest-new-failures.txt"; then
    fail "fix ($default): ctest failures differ from base apart from the dering test: $(cat "$out/ctest-new-failures.txt")"
  fi
}

rm -rf "$work"
mkdir -p "$out" "$work/jpeg"
python3 -m venv "$work/venv"
"$work/venv/bin/pip" install --quiet pillow==11.3.0
say "### $platform"
if [ "$platform" = x86-64 ] || [ "$platform" = i386 ]; then
  if ! grep -qw avx2 /proc/cpuinfo; then
    fail "the CPU has no AVX2, so the default mode is not AVX2"
  fi
fi
sources
build c "$work/src/base" 0
build base "$work/src/base" 1
build fix "$work/src/fix" 1
inputs
for mode in $modes; do
  matrix "$mode"
done
reference
checks
unit_tests
exit $status
