#!/usr/bin/env bash

set -euo pipefail

cc=$1
rounds=$2
out=dist-newstyle/guard-ab
package=JuicyPixels-sandbox
flags="-O3 -DSANDBOX -ffp-contract=off -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c $package/cbits/module.c"

mkdir -p "$out"
"$cc" --version | head -1
"$cc" $flags $sources .github/scripts/sandbox-bench.c -o "$out/guard.exe" &
"$cc" $flags -DWASM_RT_USE_MMAP=0 $sources .github/scripts/sandbox-bench.c -o "$out/bounds.exe" &
wait

for round in $(seq "$rounds"); do
  for exe in guard bounds; do
    SANDBOX_MEMORY_MB=512 "$out/$exe.exe" prepare-time 1 4320 0 0 261120 "$FIXTURES"/prepare/* | sed "s/^/$exe\t$round\tprepare\t/" >> "$out/times.tsv"
    SANDBOX_MEMORY_MB=512 "$out/$exe.exe" prepare-time 1 2000 2 0 261120 "$FIXTURES"/prepare/* | sed "s/^/$exe\t$round\tshare\t/" >> "$out/times.tsv"
    "$out/$exe.exe" time 3 16384 "$FIXTURES"/workloads/* | sed "s/^/$exe\t$round\tdecode\t/" >> "$out/times.tsv"
    "$out/$exe.exe" time 3 1024 "$FIXTURES"/workloads/* | sed "s/^/$exe\t$round\tdisplay\t/" >> "$out/times.tsv"
    "$out/$exe.exe" frames-time 3 16384 "$FIXTURES"/animations/* | sed "s/^/$exe\t$round\tframes\t/" >> "$out/times.tsv"
  done
done

python3 -I - "$out/times.tsv" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import collections
import math
import sys

best = collections.defaultdict(lambda: math.inf)
for line in open(sys.argv[1]):
    f = line.rstrip("\n").split("\t")
    exe, kind, name = f[0], f[2], f[3]
    seconds = float(f[11] if kind in ("prepare", "share", "frames") else f[10])
    key = (kind, name, f[4], f[5]) if kind in ("prepare", "share") else (kind, name)
    best[(exe, key)] = min(best[(exe, key)], seconds)
by_kind = collections.defaultdict(list)
for (exe, key), seconds in best.items():
    if exe == "guard" and ("bounds", key) in best and seconds > 0 and best[("bounds", key)] > 0:
        by_kind[key[0]].append((seconds / best[("bounds", key)], key[1]))
print("### Guard pages against bounds checks, the compiler of the core's iOS build at -O3, best of the rounds")
print()
print("| Calls | Files | Guard pages ÷ bounds checks, geometric mean | Lowest | Highest |")
print("|---|---|---|---|---|")
for kind, ratios in by_kind.items():
    values = [r for r, _ in ratios]
    low, high = min(ratios), max(ratios)
    mean = math.exp(sum(map(math.log, values)) / len(values))
    print(f"| {kind} | {len(values)} | {mean:.3f} | {low[0]:.2f} {low[1]} | {high[0]:.2f} {high[1]} |")
PY
