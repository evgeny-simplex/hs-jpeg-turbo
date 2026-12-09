#!/usr/bin/env bash

set -euo pipefail

out=$1
shift
api=https://api.github.com/repos/$GITHUB_REPOSITORY/actions

mkdir -p "$out"
for run in "$@"; do
  for artifact in $(curl -fsSL -H "Authorization: Bearer $GH_TOKEN" "$api/runs/$run/artifacts?per_page=100" |
    python3 -I -c 'import json, sys; print(" ".join(str(a["id"]) for a in json.load(sys.stdin)["artifacts"] if a["name"].startswith("modules-")))'); do
    curl -fsSL -H "Authorization: Bearer $GH_TOKEN" -o "$out/artifact.zip" "$api/artifacts/$artifact/zip"
    unzip -q -o "$out/artifact.zip" -d "$out"
    rm "$out/artifact.zip"
  done
done
ls "$out"
