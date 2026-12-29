#!/usr/bin/env bash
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
