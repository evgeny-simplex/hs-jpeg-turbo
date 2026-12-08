#!/usr/bin/env bash

set -euo pipefail

out=$1
platform=$2
modules=$3
package=JuicyPixels-sandbox
jpeg=jpeg-turbo/cbits
measure=dist-newstyle/sandbox-measure
inputs=$out/inputs
frequency=1999
checked="-DWASM_RT_MEMCHECK_BOUNDS_CHECK=1 -DWASM_RT_STACK_DEPTH_COUNT=1"
perf_flags="-g -fno-omit-frame-pointer"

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

native() {
  local name=$1 patches=$2 patch
  for patch in $patches; do
    git -C $jpeg/mozjpeg apply "$PWD/.github/scripts/$patch"
  done
  BUILD_ONLY=1 bash .github/scripts/sandbox-measure.sh "$platform" "$name|gcc-11 -O2" "perf-$name|gcc-11 -O2 $perf_flags" > /dev/null
  for patch in $patches; do
    git -C $jpeg/mozjpeg apply -R "$PWD/.github/scripts/$patch"
  done
  mv "$measure/native-$name.exe" "$measure/native-perf-$name.exe" "$out/"
}

native stock ""
native branchless "speed-branchless.patch"
native both "speed-branchless.patch speed-trellis.patch"
git -C $jpeg/mozjpeg status --short

variant() {
  local name=$1 cc=$2 module=$3 dir=$out/v-$1
  mkdir -p "$dir"
  cp .github/scripts/speed-module.c "$dir/module.c"
  cp "$module/image-wasm.c" "$module/image-wasm.h" $package/cbits/host.c "$dir/"
  $cc -DSANDBOX -ffp-contract=off -DWASM_RT_MAX_CALL_STACK_DEPTH=128 $checked -I "$dir" -I $package/cbits -I $package/cbits/wasm2c $package/cbits/aeabi.c \
    "$dir/host.c" $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c "$dir/module.c" .github/scripts/sandbox-bench.c -lpthread -lm \
    -o "$out/sandbox-$name.exe"
  rm -rf "$dir"
  echo "built sandbox-$name"
}
export -f variant
export out package checked
{
  for module in local branchless both; do
    echo "$module|gcc-11 -O2|$modules/$module"
    echo "perf-$module|gcc-11 -O2 $perf_flags|$modules/$module"
  done
} | tr '\n' '\0' | xargs -0 -P 3 -I {} bash -c 'IFS="|" read -r name cc module <<< "$1"; variant "$name" "$cc" "$module"' _ {}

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
    for exe in native-stock native-branchless native-both sandbox-local sandbox-branchless sandbox-both; do
      for case_ in "${cases[@]}"; do
        IFS="|" read -r name request file <<< "$case_"
        printf '%s\t%s\t' "$exe" "$name"
        SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 "$out/$exe.exe" prepare-time 3 $request "$inputs/$file"
      done
    done
  done
} | tee "$out/times.tsv"

sudo sysctl -w kernel.perf_event_paranoid=-1
for exe in native-perf-stock native-perf-branchless sandbox-perf-local sandbox-perf-branchless; do
  data=$out/$exe.data
  perf record -q -e cpu-clock -F $frequency --call-graph fp -o "$data" -- env SANDBOX_MEMORY_MB=512 SANDBOX_DEADLINE_MS=600000 \
    bash -c "\"$out/$exe.exe\" prepare-time 1 2000 2 0 261120 \"$inputs/photo-4321x3001.jpg\" && \"$out/$exe.exe\" prepare-time 1 2000 2 4 14000 \"$inputs/photo-4321x3001.jpg\"" > /dev/null
  perf report -i "$data" --stdio --no-children --sort symbol -n --percent-limit 0.5 2> /dev/null | sed -n '1,40p' > "$out/$exe-self.txt"
  rm -f "$data"
done
rm -f "$out"/*.exe
python3 -I - "$out" "$platform" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import math, os, sys
out, platform = sys.argv[1:]
times = {}
for line in open(os.path.join(out, "times.tsv")):
    f = line.rstrip("\n").split("\t")
    if len(f) >= 17 and f[15] == "0":
        times.setdefault((f[0], f[1]), []).append((float(f[11]) / 1e6, f[14]))
exes = ["native-stock", "native-branchless", "native-both", "sandbox-local", "sandbox-branchless", "sandbox-both"]
cases = list(dict.fromkeys(c for _, c in times))
def best(e, c):
    return min(t for t, _ in times[(e, c)])
print(f"### {platform}: encoder patches, best of two medians of 3, ms")
print()
print("| case | " + " | ".join(exes) + " |")
print("|---|" + "---|" * len(exes))
for c in cases:
    print(f"| {c} | " + " | ".join(f"{best(e, c):.0f}" for e in exes) + " |")
print()
gm = lambda v: math.exp(sum(map(math.log, v)) / len(v))
for a, b in [("native-branchless", "native-stock"), ("native-both", "native-stock"), ("sandbox-branchless", "sandbox-local"), ("sandbox-both", "sandbox-local"),
             ("sandbox-local", "native-stock"), ("sandbox-both", "native-stock")]:
    print(f"- {a} ÷ {b}: {gm([best(a, c) / best(b, c) for c in cases]):.3f}")
sizes = {(e, c): {s for _, s in times[(e, c)]} for e, c in times}
print(f"- output sizes equal across builds: {all(len({frozenset(sizes[(e, c)]) for e in exes}) == 1 for c in cases)}")
print()
for exe in ["native-perf-stock", "native-perf-branchless", "sandbox-perf-local", "sandbox-perf-branchless"]:
    print(f"{exe}, photo fitted within 2000, two outputs, top self time:")
    print()
    print("```")
    print(open(os.path.join(out, f"{exe}-self.txt")).read())
    print("```")
PY
