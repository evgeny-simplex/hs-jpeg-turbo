#!/usr/bin/env bash

set -euo pipefail

command=$1
platform=$2
root=$PWD
here=$root/.github/scripts/mozjpeg-speed
report=$root/.github/scripts/mozjpeg-report
work=$root/dist-newstyle/mozjpeg-speed
out=$work/out/$platform-$command
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
jobs=$(getconf _NPROCESSORS_ONLN)
python=$work/venv/bin/python
rounds=${ROUNDS:-7}
cases=${CASES:-16000}
case $platform in
  i386) cflags=-m32 ;;
  i386-sse) cflags="-m32 -msse2 -mfpmath=sse" ;;
  *) cflags= ;;
esac
arith=0
if [ "$command" = identity ]; then
  arith=1
fi
trellis=("$here"/trellis/*.patch)
progressive=("$here"/progressive/*.patch)
variants=(base)
for ((k = 1; k <= ${#trellis[@]}; k++)); do
  variants+=("t$k")
done
for ((k = 1; k <= ${#progressive[@]}; k++)); do
  variants+=("p$k")
done
variants+=(all)
endpoints=(base "t${#trellis[@]}" p1 "p${#progressive[@]}" all)
options=("" "-quality 50" "-quality 95" "-baseline" "-notrellis" "-fastcrush" "-sample 1x1" "-grayscale" "-tune-ssim -quant-table 2"
  "-restart 1" "-arithmetic" "-dc-scan-opt 2 -notrellis-dc" "-revert -progressive" "-dct float" "-noovershoot")
status=0

say() {
  echo "$*" | tee -a "$summary" >> "$out/results.md"
}

fail() {
  say "- FAILED: $*"
  status=1
}

parent_of() {
  case $1 in
    base | t1 | p1) echo base ;;
    t*) echo "t$((${1#t} - 1))" ;;
    p*) echo "p$((${1#p} - 1))" ;;
    all) echo "p${#progressive[@]}" ;;
  esac
}

patches_of() {
  case $1 in
    base) ;;
    t*) printf '%s\n' "${trellis[@]:0:${1#t}}" ;;
    p*) printf '%s\n' "${progressive[@]:0:${1#p}}" ;;
    all) printf '%s\n' "${trellis[@]}" "${progressive[@]}" ;;
  esac
}

sources() {
  local variant patch
  git clone --quiet https://github.com/mozilla/mozjpeg "$work/src/master"
  for variant in "${variants[@]}"; do
    git -C "$work/src/master" worktree add --quiet --detach "$work/src/$variant" HEAD
    for patch in $(patches_of "$variant"); do
      git -C "$work/src/$variant" apply "$patch"
    done
  done
  say "- mozjpeg master $(git -C "$work/src/master" rev-parse --short=10 HEAD); variants: base = master, t1..t${#trellis[@]} and p1..p${#progressive[@]} add the trellis and the progressive encoder commits in order, all = both series"
  say "- compiler: $(cc --version | head -1); $(cmake --version | head -1)$(command -v nasm > /dev/null && echo "; $(nasm -v)")"
}

build() {
  local name=$1 log=$work/build-$1.log
  if ! CFLAGS="$cflags" LDFLAGS="$cflags" cmake -S "$work/src/$name" -B "$work/build/$name" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=0 -DENABLE_SHARED=0 -DENABLE_STATIC=1 -DWITH_SIMD=1 -DWITH_TURBOJPEG=0 -DPNG_SUPPORTED=0 -DWITH_ARITH_ENC=$arith \
    -DWITH_ARITH_DEC=$arith > "$log" 2>&1 ||
    ! cmake --build "$work/build/$name" --parallel "$jobs" >> "$log" 2>&1; then
    tail -n 80 "$log"
    return 1
  fi
  if [ -x "$work/build/$name/cjpeg-static" ]; then
    cp "$work/build/$name/cjpeg-static" "$work/build/$name/cjpeg.exe"
  else
    cp "$work/build/$name/cjpeg" "$work/build/$name/cjpeg.exe"
  fi
}

corpus() {
  local i
  mkdir -p "$work/kodak" "$work/inputs"
  for i in $(seq -w 1 24); do
    curl -fsSL --retry 3 -o "$work/kodak/kodim$i.png" "https://r0k.us/graphics/kodak/kodak/kodim$i.png"
    "$python" -I "$report/images.py" convert "$work/kodak/kodim$i.png" "$work/inputs/kodim$i.ppm"
  done
  (cd "$work/kodak" && sha256sum kodim*.png) > "$out/kodak.sha256"
}

inputs() {
  cc -O2 "$report/gen.c" -o "$work/gen"
  "$work/gen" "$work/inputs"
  "$python" -I "$report/images.py" render text "$work/inputs/text.pgm"
  "$python" -I "$report/images.py" render drawing "$work/inputs/drawing.ppm"
  cp "$work/src/master/testimages/testorig.ppm" "$work/inputs/photo.ppm"
  cp "$work/src/master/testimages/"*.bmp "$work/inputs/"
}

timing() {
  local variant programs= names=
  for variant in "${variants[@]}"; do
    programs="$programs${programs:+,}$work/build/$variant/cjpeg.exe"
    names="$names${names:+,}$variant:$(parent_of "$variant")"
  done
  say ""
  say "#### $platform: cjpeg with the default settings over the 24 Kodak images"
  say ""
  lscpu | grep -E 'Model name|^CPU\(s\)' | sed 's/^/- /' | tee -a "$summary" >> "$out/results.md"
  say ""
  "$python" -I "$here/bench.py" "$rounds" "$out/timing.md" "$names" "$programs" "$work"/inputs/kodim*.ppm
  cat "$out/timing.md" | tee -a "$summary" >> "$out/results.md"
}

encode() {
  local variant=$1 set=$2 input=$3 file
  file=$work/jpeg/$variant-$set-$(basename "${input%.*}").jpg
  "$work/build/$variant/cjpeg.exe" ${options[$set]} -outfile "$file" "$input"
  echo "$file"
}

identity() {
  local variant set input differing count
  mkdir -p "$work/jpeg"
  say ""
  say "#### $platform: cjpeg outputs of each variant against base"
  say ""
  for set in "${!options[@]}"; do
    for input in "$work"/inputs/*; do
      encode base "$set" "$input" > /dev/null
    done
  done
  for variant in "${variants[@]:1}"; do
    differing=
    count=0
    for set in "${!options[@]}"; do
      if [ "$set" != 0 ] && [[ ! " ${endpoints[*]} " =~ " $variant " ]]; then
        continue
      fi
      for input in "$work"/inputs/*; do
        count=$((count + 1))
        if ! cmp -s "$(encode "$variant" "$set" "$input")" "$work/jpeg/base-$set-$(basename "${input%.*}").jpg"; then
          differing="$differing [${options[$set]:-defaults}] $(basename "$input")"
        fi
      done
      rm -f "$work/jpeg/$variant-$set-"*.jpg
    done
    if [ -n "$differing" ]; then
      fail "$variant: differs from base in:$differing"
    else
      say "- $variant: $count encodes identical to base"
    fi
  done
  say ""
  say "- option sets: $(printf '[%s] ' "${options[@]}" | sed 's/\[\]/[defaults]/'); inputs: $(ls "$work/inputs" | tr '\n' ' ')"
}

harness() {
  local variant library k pids
  say ""
  say "#### $platform: speed-diff encode cases, each variant against base"
  say ""
  for variant in "${endpoints[@]}"; do
    library=$(find "$work/build/$variant" -name libjpeg.a | head -n 1)
    cc $cflags -O2 -I "$work/build/$variant" -I "$work/src/$variant" "$root/.github/scripts/speed-review/speed-diff.c" "$root/jpeg-turbo/cbits/encode.c" \
      "$library" -lm -o "$work/build/$variant/speed-diff"
    pids=()
    for ((k = 0; k < jobs; k++)); do
      "$work/build/$variant/speed-diff" encode $((k * cases / jobs)) $((cases / jobs)) "$work/inputs/kodim03.ppm" "$work/inputs/kodim15.ppm" \
        "$work/inputs/kodim23.ppm" > "$work/harness-$variant.$k" &
      pids+=($!)
    done
    for k in "${pids[@]}"; do
      wait "$k"
    done
    cat "$work/harness-$variant".* > "$out/harness-$variant.txt"
    if [ "$variant" != base ]; then
      if cmp -s "$out/harness-base.txt" "$out/harness-$variant.txt"; then
        say "- $variant: $(wc -l < "$out/harness-$variant.txt") encode cases identical to base"
      else
        fail "$variant: speed-diff output differs from base: $(diff "$out/harness-base.txt" "$out/harness-$variant.txt" | head -5 | tr '\n' ' ')"
      fi
    fi
  done
}

unit_tests() {
  local variant log
  say ""
  say "#### $platform: ctest"
  say ""
  for variant in "${endpoints[@]}"; do
    log=$out/ctest-$variant.txt
    (cd "$work/build/$variant" && ctest -j "$jobs" --timeout 900 > "$log" 2>&1) || true
    say "- $variant: $(grep -m1 'tests passed' "$log" || echo 'no summary')"
    grep -E '^[[:space:]]+[0-9]+ - ' "$log" | sed 's/^[[:space:]]*[0-9]* - //' > "$log.failed" || true
    if [ -s "$log.failed" ]; then
      say '```'
      cat "$log.failed" | tee -a "$summary" >> "$out/results.md"
      say '```'
    fi
    if [ "$variant" != base ] && ! diff -q "$out/ctest-base.txt.failed" "$log.failed" > /dev/null; then
      fail "$variant: ctest failures differ from base"
    fi
  done
}

rm -rf "$work"
mkdir -p "$out"
python3 -m venv "$work/venv"
"$work/venv/bin/pip" install --quiet pillow==11.3.0
say "### $platform $command"
sources
for variant in "${variants[@]}"; do
  build "$variant"
done
corpus
case $command in
  timing)
    timing
    unit_tests
    ;;
  identity)
    inputs
    identity
    harness
    unit_tests
    ;;
esac
exit $status
