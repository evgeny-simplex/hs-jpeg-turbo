#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
package=JuicyPixels-sandbox
cabal_file=$package/$package.cabal
names=()

mkdir -p "$out"
cp $cabal_file "$out/stock.cabal"
cp "$LFI/include/lfi_core.h" "$LFI/include/lfi_linux.h" $package/cbits/

for spec in "$@"; do
  IFS="|" read -r name kind level environment <<< "$spec"
  if [ "$kind" = lfi ]; then
    bash .github/scripts/lfi-image.sh "$GUESTS/guest-$level.lfi" $package/cbits/lfi-image.c
  fi
  python3 -I .github/scripts/lfi-cabal.py "$out/stock.cabal" $cabal_file "$kind" "$level" "$LFI"
  grep -n -E "cc-options|lfi|extra-lib" $cabal_file
  rm -rf dist-newstyle/build/*/*/JuicyPixels-sandbox-*
  started=$(date +%s)
  cabal build --enable-tests JuicyPixels-sandbox
  echo "$name: built in $(($(date +%s) - started)) s" | tee -a "$out/builds.txt"
  exe=$(find dist-newstyle/build -type f -perm -u+x -name JuicyPixels-sandbox-test | head -1)
  if env $environment /usr/bin/time -o "$out/rss-$name.txt" -f "%M" "$exe" -p '/prepareSameAsReference/' > "$out/gate-$name.log" 2>&1; then
    echo "$name: passed" | tee -a "$out/builds.txt"
  else
    echo "$name: failed with status $?" | tee -a "$out/builds.txt"
  fi
  tail -5 "$out/gate-$name.log"
  names+=("$name")
done
cp "$out/stock.cabal" $cabal_file
rm -f $package/cbits/lfi_core.h $package/cbits/lfi_linux.h $package/cbits/lfi-image.c
python3 -I .github/scripts/lfi-gate.py "$out" "${names[@]}" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
