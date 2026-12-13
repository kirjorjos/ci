#!/usr/bin/env bash
# Pins the chore's way back from an expired manifest. The manifest names the baseline pictures a
# merge has to write; the run keeps it for a week, and once it is gone the pictures are not
# recoverable from anywhere - so the chore has to make them again, rather than warn and leave the
# merged line carrying the pictures its merge replaced.
#
# Three parts make that work and each fails quietly:
#   - a re-render job calling the same node matrix the pull request ran, on the merged head and
#     compared against this line (without `compare_baselines` every leg compares against its own
#     working tree, reports no mismatch, and the chore goes green having written nothing);
#   - a sync that waits for it and reads this run's artifacts when the pull request's copy is gone;
#   - an apply that trusts a re-rendered manifest only when the re-render passed, because a failed
#     leg still uploads its captures - ones whose determinism rerun never ran.
#
#   bash mc-mods-stonecutter/tests/screenshot-rederive.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
chore="$root/templates/.github/workflows/post-merge-screenshot-sync.yml"
matrix="$root/../.github/workflows/type-node-matrix.yml"

failed=0

# line <what> <text>: a whole line, exactly.
line() {
  if ! grep -qxF -- "$2" "$chore"; then
    echo "::error::$1" >&2
    failed=1
  fi
}

# want <what> <text>: that text, anywhere in the chore.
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

# The matrix is only a re-derivation if it still takes the branch to compare against: a type that
# ignored it would report nothing, and the chore would write nothing from a green run.
if ! grep -qF 'inputs.compare_baselines' "$matrix"; then
  echo "::error::the node matrix ignores compare_baselines, so a re-render reports no mismatch" >&2
  failed=1
fi

if ((failed)); then
  exit 1
fi
echo "An expired manifest is re-derived by the same matrix, applied from this run, and only when it passed."
