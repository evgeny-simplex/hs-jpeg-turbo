#!/usr/bin/env bash

set -euo pipefail

objects=$1
helpers() {
  llvm-nm -j "$@" "$objects"/*.o | grep '^__aeabi_' | sort -u
}

undefined=$(comm -23 <(helpers -u) <(helpers --defined-only))
echo "ARM EABI helpers that the objects in $objects call and do not define: $(echo $undefined)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
! printf '%s\n' $undefined | grep -E '^__aeabi_(u?l2[fd]|[fd]2u?lz)$'
