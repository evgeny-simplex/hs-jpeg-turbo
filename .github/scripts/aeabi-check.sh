#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
mkdir -p "$(dirname "$out")"
"$@" -O2 -D__aeabi_l2f=tested_l2f -D__aeabi_ul2f=tested_ul2f -D__aeabi_l2d=tested_l2d -D__aeabi_ul2d=tested_ul2d JuicyPixels-sandbox/cbits/aeabi.c \
  .github/scripts/aeabi-check.c -o "$out"
