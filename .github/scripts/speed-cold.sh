#!/usr/bin/env bash

set -euo pipefail

out=$1
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
inputs=$out/inputs
flags="-DSANDBOX -ffp-contract=off -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1"

mkdir -p "$out" "$inputs"
lscpu | sed -n '1,20p'

jpeg_sources=$(cat $package/guest/mozjpeg.txt)
neon=
if [ "$(uname -m)" = aarch64 ]; then
  jpeg_sources="$jpeg_sources $(sed -n '/if arch(aarch64)/,/if arch(arm)/p' jpeg-turbo/jpeg-turbo.cabal | sed -n "s|^ *cbits/\\(.*\\.c\\)$|$jpeg/\\1|p")"
  neon=-DNEON_INTRINSICS
fi
gcc-11 -O2 $neon -I $jpeg -I $jpeg/mozjpeg $jpeg_sources $jpeg/encode.c $package/test/jpeg.c .github/scripts/speed-inputs.c -lm -o "$out/inputs.exe"
"$out/inputs.exe" "$inputs"
python3 -I .github/scripts/speed-png.py "$inputs/photo-900x700.rgb" 900 700 "$inputs/photo-900x700.png"
rm "$inputs/photo-900x700.rgb" "$out/inputs.exe"

build() {
  local name=$1 cc=$2 module=$3 dir=$out/v-$1
  mkdir -p "$dir"
  cp "$module" "$dir/module.c"
  cp $package/cbits/image-wasm.c "$dir/"
  $cc $flags -I "$dir" -I $package/cbits -I $package/cbits/wasm2c $package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c \
    $package/cbits/wasm2c/wasm-rt-mem-impl.c "$dir/module.c" .github/scripts/sandbox-bench.c -lpthread -lm -o "$out/sandbox-$name.exe"
  rm -rf "$dir"
  echo "built sandbox-$name"
}
export -f build
export out package flags
{
  echo "local|gcc-11 -O2|$package/cbits/module.c"
  echo "cold|gcc-11 -O2|.github/scripts/speed-module-cold.c"
  echo "local-clang|clang -O2|$package/cbits/module.c"
  echo "cold-clang|clang -O2|.github/scripts/speed-module-cold.c"
  echo "local-clang-O3|clang -O3|$package/cbits/module.c"
  echo "cold-clang-O3|clang -O3|.github/scripts/speed-module-cold.c"
} | tr '\n' '\0' | xargs -0 -P 3 -I {} bash -c 'IFS="|" read -r name cc module <<< "$1"; build "$name" "$cc" "$module"' _ {}

cases=(
  "photo-fitted-file|2000 2 0 261120|photo-4321x3001.jpg"
  "photo-fitted-uri|2000 2 4 14000|photo-4321x3001.jpg"
  "photo-halved-file|4320 0 0 261120|photo-4321x3001.jpg"
  "photo-halved-uri|4320 0 4 14000|photo-4321x3001.jpg"
  "progressive-halved-file|4320 0 0 261120|progressive-1600x1200.jpg"
  "progressive-halved-uri|4320 0 4 14000|progressive-1600x1200.jpg"
  "png-halved-file|4320 0 0 261120|photo-900x700.png"
  "png-halved-uri|4320 0 4 14000|photo-900x700.png"
)

{
  for round in 1 2; do
    for exe in local cold local-clang cold-clang local-clang-O3 cold-clang-O3; do
      for case_ in "${cases[@]}"; do
        IFS="|" read -r name request file <<< "$case_"
        printf '%s\t%s\t' "$exe" "$name"
        SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/sandbox-$exe.exe" prepare-time 3 $request "$inputs/$file"
      done
    done
  done
} | tee "$out/times.tsv"
rm -f "$out"/*.exe
python3 -I - "$out" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import math, os, sys
out = sys.argv[1]
times = {}
for line in open(os.path.join(out, "times.tsv")):
    f = line.rstrip("\n").split("\t")
    if len(f) >= 17 and f[15] == "0":
        times.setdefault((f[0], f[1]), []).append((float(f[11]) / 1e6, f[13], f[14]))
cases = list(dict.fromkeys(c for _, c in times))
best = lambda e, c: min(t for t, _, _ in times[(e, c)])
gm = lambda v: math.exp(sum(map(math.log, v)) / len(v))
print("### refuel declared cold, best of two medians of 3")
print()
for a, b in [("cold", "local"), ("cold-clang", "local-clang"), ("cold-clang-O3", "local-clang-O3")]:
    print(f"- {a} ÷ {b}: {gm([best(a, c) / best(b, c) for c in cases]):.3f}")
same = all(len({(i, s) for e in ["local", "cold", "local-clang", "cold-clang", "local-clang-O3", "cold-clang-O3"] for _, i, s in times[(e, c)]}) == 1 for c in cases)
print(f"- iterations and output sizes equal across builds: {same}")
PY
