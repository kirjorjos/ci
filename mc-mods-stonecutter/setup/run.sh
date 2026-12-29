#!/usr/bin/env bash
set -euo pipefail

file=.github/metadata.json
if [[ ! -f $file ]]; then
  echo "::error::no $file; nothing declares setup steps"
  exit 1
fi

mapfile -t steps < <(jq -r '(.setup // [])[]' "$file")
for step in "${steps[@]}"; do
  [[ -n ${step//[[:space:]]/} ]] || continue
  echo "::group::setup: $step"
  bash -euo pipefail -c "$step"
  echo "::endgroup::"
done
