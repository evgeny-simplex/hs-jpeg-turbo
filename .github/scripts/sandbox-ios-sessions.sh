#!/usr/bin/env bash

set -euo pipefail

file=$1
needed=$2
out=dist-newstyle/sandbox-ios-sessions
package=JuicyPixels-sandbox
flags="-DSANDBOX -ffp-contract=off -DWASM_RT_STACK_DEPTH_COUNT=1 -DWASM_RT_MAX_CALL_STACK_DEPTH=128 -I $package/cbits -I $package/cbits/wasm2c"
sources="$package/cbits/aeabi.c $package/cbits/host.c $package/cbits/clock.c $package/cbits/wasm2c/wasm-rt-mem-impl.c $package/cbits/module.c"

mkdir -p "$out"
xcrun -sdk iphonesimulator clang -O2 -target arm64-apple-ios16.0-simulator $flags $sources .github/scripts/sandbox-bench.c -o "$out/sandbox.exe"
udid=$(xcrun simctl list devices available | grep iPhone | grep -m1 -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}')
xcrun simctl list devices available | grep "$udid"
xcrun simctl boot "$udid"
sessions=$(xcrun simctl spawn "$udid" "$PWD/$out/sandbox.exe" confined 63 "$needed" "$file" || true)
echo "iOS simulator: $sessions" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
opened=$(echo "$sessions" | sed -n 's/.*	\([0-9]*\) of at most 64.*/\1/p')
[ "${opened:-0}" -ge "$needed" ]
