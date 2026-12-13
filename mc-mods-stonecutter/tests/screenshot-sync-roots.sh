#!/usr/bin/env bash
# Pins the baseline roots a sync stages: `tests/baselines` plus `versions/tests/<mc>/baselines` for
# every Minecraft version in the tree. A root that is missing is a picture the run reported, wrote
# and never committed - so the merge lands without the image it replaced.
#
# This is where the post-merge chore of the single-tree product failed. It listed `versions/tests`
# with `git ls-tree -d`, which answers the directory itself rather than its children, so stripping
# the prefix built `versions/tests/versions/tests/baselines`; the chore then staged `tests/baselines`
# alone, found a clean tree when its only finding was a version's picture, and pushed nothing. The
# same listing restores a leg's base baselines in the matrix, where it left every version comparing
# against its own pictures instead of the base branch's.
#
# The block is extracted from the workflows rather than copied, because a test of a copy keeps
# passing after the workflow changes. A temp repository supplies the layout the listing reads; the
# trigger is checked too, because a pattern that never matches is a chore that never writes anything
# (`*/development` does not match `development` - `*` does not cross a slash).
#
#   bash mc-mods-stonecutter/tests/screenshot-sync-roots.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

repo=$work/repo
mkdir -p "$repo/tests/baselines/fabric" \
  "$repo/versions/tests/1.12/baselines/forge" \
  "$repo/versions/tests/1.21.4/baselines/fabric"
for picture in tests/baselines/fabric/world-settled.png \
  versions/tests/1.12/baselines/forge/world-settled.png \
  versions/tests/1.21.4/baselines/fabric/world-settled.png; do
  printf 'png\n' > "$repo/$picture"
done
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm layout

failed=0

# The roots block of one workflow, dedented: from `roots=(tests/baselines)` to the `done` that
# closes the listing loop. Dedenting takes the body's own indentation out of the way, because the
# step sits under a job under a workflow and that depth is not something to hard-code here.
extract() {
  awk '
    /^ *roots=\(tests\/baselines\)$/ { grab = 1 }
    grab {
      sub(/^ +/, "")
      print
    }
    grab && /done < <\(git ls-tree/ { exit }
  ' "$1"
}

# check <workflow> <label>
check() {
  local workflow="$1" label="$2" script roots count
  script=$work/roots.sh
  extract "$workflow" > "$script"
  if ! grep -q 'ls-tree' "$script"; then
    echo "::error::could not extract the roots block from $label" >&2
    failed=1
    return
  fi
  roots="$(cd "$repo" && export base="$(git rev-parse HEAD)" &&
    bash -c 'source "$1"; printf "%s\n" "${roots[@]}"' _ "$script")"
  echo "--- $label ---"
  printf '%s\n' "$roots"

  for want in tests/baselines versions/tests/1.12/baselines versions/tests/1.21.4/baselines; do
    if ! grep -Fxq "$want" <<<"$roots"; then
      echo "::error::$label does not stage $want" >&2
      failed=1
    fi
  done
  if grep -q 'versions/tests/versions/tests' <<<"$roots"; then
    echo "::error::$label stages the version root as a listing of itself" >&2
    failed=1
  fi
  count="$(wc -l <<<"$roots")"
  if [[ "$count" != "3" ]]; then
    echo "::error::$label stages $count roots; the tree has three" >&2
    failed=1
  fi
}

check "$root/templates/.github/workflows/post-merge-screenshot-sync.yml" "post-merge chore"
check "$root/templates/.github/workflows/pr-validation.yml" "pull request write"
check "$root/../.github/workflows/type-node-matrix.yml" "matrix base restore"

# The chore only runs where its trigger reaches. A merge into `development` is a push with no slash
# in the branch name, which is exactly what `*/development` cannot match.
branches="$(awk '/^on:/ { on = 1 } on && /branches:/ { print; exit }' \
  "$root/templates/.github/workflows/post-merge-screenshot-sync.yml")"
case "$branches" in
  *'"development"'*) ;;
  *)
    echo "::error::the post-merge chore does not trigger on development: ${branches:-no branches: line}" >&2
    failed=1
    ;;
esac

if ((failed)); then
  exit 1
fi
echo "Every sync stages the root project's tree and one per Minecraft version, and the chore runs on development."
