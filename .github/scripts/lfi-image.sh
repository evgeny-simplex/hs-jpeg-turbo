#!/usr/bin/env bash

set -euo pipefail

guest=$(readlink -f "$1")
output=$2

cat > "$output" <<EOF
__asm__(".section .rodata\\n.balign 16\\n.globl sandbox_lfi_image\\nsandbox_lfi_image:\\n.incbin \\"$guest\\"\\n.globl sandbox_lfi_image_end\\nsandbox_lfi_image_end:\\n.previous\\n");
EOF
