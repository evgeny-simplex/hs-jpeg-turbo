#!/usr/bin/env bash

set -euo pipefail

out=$1
package=JuicyPixels-sandbox
mkdir -p "$out"
cp $package/cbits/module.c "$out/module.c"
cc --version | head -1

gate() {
  local name=$1 module=$2 start
  cp "$module" $package/cbits/module.c
  rm -rf dist-newstyle/build/*/*/JuicyPixels-sandbox-*
  start=$(date +%s)
  cabal build --enable-tests JuicyPixels-sandbox
  echo "$name: built in $(($(date +%s) - start)) s"
  cabal test --enable-tests --test-show-details=direct --test-options='-p /prepareSameAsReference/' JuicyPixels-sandbox | tee "$out/gate-$name.log"
}

gate local "$out/module.c"
gate cold .github/scripts/speed-module-cold.c
gate local-again "$out/module.c"
gate cold-again .github/scripts/speed-module-cold.c
cp "$out/module.c" $package/cbits/module.c
python3 -I .github/scripts/speed-gate.py "$out" local cold local-again cold-again | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
