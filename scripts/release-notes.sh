#!/bin/bash
# Prints the CHANGELOG.md section for the version in VERSION; fails if there is none.
set -euo pipefail
cd "$(dirname "$0")/.."
v=$(<VERSION)
notes=$(awk -v h="## [$v]" 'index($0, h) == 1 {f=1; next} /^## / && f {exit} f' CHANGELOG.md)
[[ -n "${notes//[[:space:]]/}" ]] || { echo "CHANGELOG.md has no entry for $v" >&2; exit 1; }
printf '%s\n' "$notes"
