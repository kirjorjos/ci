#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
chore="$root/templates/.github/workflows/post-merge-screenshot-sync.yml"
matrix="$root/../.github/workflows/type-node-matrix.yml"

failed=0

line() {
  if ! grep -qxF -- "$2" "$chore"; then
    echo "::error::$1" >&2
    failed=1
  fi
}

want() {
  if ! grep -qF -- "$2" "$chore"; then
    echo "::error::$1" >&2
    failed=1
  fi
}

line "the chore has no re-render job" "  render:"
want "the re-render does not call the shared node matrix" \
  "uses: kirjorjos/ci/.github/workflows/type-node-matrix.yml@mc-mods-stonecutter/v1"
want "the re-render does not run on the merged head" \
  'checkout_ref: ${{ needs.plan.outputs.head_sha }}'
want "the re-render does not compare against this line's baselines" \
  'compare_baselines: ${{ github.ref_name }}'
want "the re-render does not stay out of the way while the manifest is still there" \
  "needs.plan.outputs.mode == 'rederive'"
want "the sync does not wait for the re-render" \
  "needs: [slot, plan, render]"
want "the manifest is not read from this run when the pull request's copy is gone" \
  "RUN_ID: \${{ needs.plan.outputs.mode == 'artifact' && needs.plan.outputs.run_id || github.run_id }}"
want "a re-rendered manifest is applied without the re-render having passed" \
  "(needs.plan.outputs.mode == 'artifact' || needs.render.result == 'success')"

if ! grep -qF 'inputs.compare_baselines' "$matrix"; then
  echo "::error::the node matrix ignores compare_baselines, so a re-render reports no mismatch" >&2
  failed=1
fi

if ((failed)); then
  exit 1
fi
echo "An expired manifest is re-derived by the same matrix, applied from this run, and only when it passed."
