#!/usr/bin/env bash

set -euo pipefail

out=dist-newstyle/colour-compare
skcms=JuicyPixels-sandbox/guest/skcms
cc="$WASI_SDK/bin/clang --target=wasm32-wasip1 --sysroot=$WASI_SDK/share/wasi-sysroot -O2 -msimd128"
link="-mexec-model=reactor -Wl,--export=convert"
sandbox_flags="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I JuicyPixels-sandbox/cbits/wasm2c"

measure() {
  local name=$1 version=$2
  shift 2
  mkdir -p "$out/$name"
  (cd "$out/$name" && $cc "$@" -c)
  $cc "$out/$name"/*.o $link -o "$out/$name.wasm"
  "$WABT/bin/wasm2c" --module-name="${name/-/_}" -o "$out/$name-wasm.c" "$out/$name.wasm"
  gcc -O2 -ffp-contract=off $sandbox_flags -c "$out/$name-wasm.c" -o "$out/$name-wasm.o"
  printf '| %s | %s | %s | %d | %s | %s | %s |\n' "$name" "$version" "$(wc -l < ".github/scripts/colour-$name.c")" \
    $((16#$("$WABT/bin/wasm-objdump" -h "$out/$name.wasm" | sed -n 's/^ *Code start=.*size=0x\([0-9a-f]*\).*/\1/p'))) "$(wc -c < "$out/$name.wasm")" \
    "$(wc -c < "$out/$name-wasm.c")" "$(size "$out/$name-wasm.o" | sed -n '2s/^ *\([0-9]*\).*/\1/p')"
}

rm -rf "$out"
mkdir -p "$out"
{
  echo "### skcms and Little CMS compiled to WebAssembly by wasi-sdk 34 with the module's flags and translated to C by wasm2c 1.0.42"
  echo
  echo "Each library with a glue that parses a profile and converts premultiplied RGBA8 and 6 RGB8 colours to floats into sRGB; the text of the C compiled by gcc -O2."
  echo
  echo "| Library | Version | Glue lines | Code bytes | .wasm bytes | C bytes | Text bytes of the C |"
  echo "|---|---|---|---|---|---|---|"
  measure skcms "f0bbebbe, Chrome 158" -DNDEBUG -DSKCMS_HAS_MUSTTAIL=0 -fno-exceptions -fno-rtti -I "$PWD/$skcms" "$PWD/$skcms"/skcms.cc \
    "$PWD/$skcms"/src/skcms_TransformBaseline.cc -x c "$PWD/.github/scripts/colour-skcms.c"
  measure lcms2 2.20 -DCMS_NO_PTHREADS=1 -I "$LCMS2/include" "$LCMS2"/src/*.c "$PWD/.github/scripts/colour-lcms2.c"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
