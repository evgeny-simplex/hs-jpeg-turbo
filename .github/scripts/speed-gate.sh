#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
package=JuicyPixels-sandbox
cabal_file=$package/$package.cabal

mkdir -p "$out/stock"
cp $package/cbits/image-wasm.c $package/cbits/image-wasm.h "$out/stock/"
cp $cabal_file "$out/stock.cabal"
cc --version | head -1

gate() {
  local name=$1 module=$2 level=$3 start
  cp "$module/image-wasm.c" "$module/image-wasm.h" $package/cbits/
  python3 -I - "$out/stock.cabal" "$cabal_file" "$level" <<'PY'
import sys

source, target, level = sys.argv[1:]
text = open(source).read()
old = "  cc-options: -O2 -ffp-contract=off"
if text.count(old) != 1:
    sys.exit("the cabal file has no single cc-options line at -O2")
open(target, "w").write(text.replace(old, f"  cc-options: -{level} -ffp-contract=off"))
PY
  grep -n "cc-options" $cabal_file
  rm -rf dist-newstyle/build/*/*/JuicyPixels-sandbox-*
  start=$(date +%s)
  cabal build --enable-tests JuicyPixels-sandbox
  echo "$name: built in $(($(date +%s) - start)) s" | tee -a "$out/builds.txt"
  cabal test --enable-tests --test-show-details=direct --test-options='-p /prepareSameAsReference/' JuicyPixels-sandbox | tee "$out/gate-$name.log"
}

names=()
for entry in "$@"; do
  IFS="|" read -r name module level <<< "$entry"
  gate "$name" "${module/STOCK/$out/stock}" "$level"
  names+=("$name")
done
cp "$out/stock.cabal" $cabal_file
python3 -I .github/scripts/speed-gate.py "$out" "${names[@]}" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
