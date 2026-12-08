#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
mkdir -p "$(dirname "$out")"
"$@" -O2 -D__aeabi_l2f=tested_l2f -D__aeabi_ul2f=tested_ul2f -D__aeabi_l2d=tested_l2d -D__aeabi_ul2d=tested_ul2d -D__aeabi_f2lz=tested_f2lz \
  -D__aeabi_f2ulz=tested_f2ulz -D__aeabi_d2lz=tested_d2lz -D__aeabi_d2ulz=tested_d2ulz JuicyPixels-sandbox/cbits/aeabi.c \
  .github/scripts/aeabi-check.c -o "$out"
