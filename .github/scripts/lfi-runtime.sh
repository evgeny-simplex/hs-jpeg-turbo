#!/usr/bin/env bash

set -euo pipefail

dir=$1
revision=6675e106bb0133602a842cfe9218875235618477

rm -rf "$dir"
git clone --quiet https://github.com/lfi-project/lfi-runtime "$dir/src"
git -C "$dir/src" checkout --quiet "$revision"
meson setup "$dir/build" "$dir/src" -Denable_sbox=false -Denable_examples=false
ninja -C "$dir/build"
mkdir -p "$dir/lib" "$dir/include"
cp "$dir/build/liblfi.a" "$dir/lib/"
cp "$dir/src/core/include/lfi_core.h" "$dir/src/linux/include/lfi_linux.h" "$dir/include/"
{
  echo "lfi-runtime $revision"
  echo "lfi-verifier $(git -C "$dir/src/subprojects/lfi-verifier" rev-parse HEAD)"
  ls -l "$dir/lib/liblfi.a"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
