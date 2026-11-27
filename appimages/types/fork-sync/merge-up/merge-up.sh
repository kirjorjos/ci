#!/usr/bin/env bash
# Mirrors the *intent* of upstream merging its development branch into a release branch: when the
# release branch contains upstream's source tip, the fork's release branch merges the fork's own
# source branch (which carries the custom commits) too.
#
# Replaying upstream's merge does not bring our change: both of that merge's parents are upstream
# commits, and our custom commit is not one of them. This is the step that puts it on the release
# line, so the next tag cut there contains it.
set -euo pipefail

: "${GITHUB_OUTPUT:=/dev/null}"
: "${GITHUB_STEP_SUMMARY:=/dev/null}"

config=${APPIMAGE_FORK_SYNC_CONFIG:-.github/appimage-fork-sync.json}

cd "$(git rev-parse --show-toplevel)"

die() { echo "::error::$*" >&2; exit 1; }
note() { echo "$*" >&2; }

[[ -f $config ]] || die "missing $config"
cfg() { jq -er "$1" "$config"; }

upstream=$(cfg .upstream)
upstream_url=$(jq -r '.upstream_url // empty' "$config")
[[ -n $upstream_url ]] || upstream_url="https://github.com/${upstream}.git"
source_branch=$(cfg '.source_branch // "develop"')
release_glob=$(cfg '.release_branch_glob // "release-*.x"')

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git remote remove upstream 2>/dev/null || true
git remote add upstream "$upstream_url"
git fetch --prune --quiet upstream '+refs/heads/*:refs/remotes/upstream/*'
git fetch --prune --quiet origin '+refs/heads/*:refs/remotes/origin/*'

failures='[]'
fail() {
  local what=$1 reason=$2
  note "::warning::$what: $reason"
  failures=$(jq -c --arg b "$what" --arg r "$reason" '. + [{branch: $b, reason: $r}]' <<<"$failures")
}

merged=0
mapfile -t upstream_branches < <(
  git for-each-ref --format='%(refname:short)' refs/remotes/upstream | sed 's|^upstream/||'
)

for branch in "${upstream_branches[@]}"; do
  # shellcheck disable=SC2053 # the glob is the point: release-*.x
  [[ $branch == $release_glob ]] || continue
  git rev-parse -q --verify "refs/remotes/origin/${branch}" >/dev/null || continue
  git rev-parse -q --verify "refs/remotes/origin/${source_branch}" >/dev/null || continue

  if ! git merge-base --is-ancestor "refs/remotes/upstream/${source_branch}" "refs/remotes/upstream/${branch}"; then
    continue
  fi
  if git merge-base --is-ancestor "refs/remotes/origin/${source_branch}" "refs/remotes/origin/${branch}"; then
    note "$branch already contains $source_branch"
    continue
  fi

  wt=$(mktemp -d)
  if ! git worktree add --detach --quiet "$wt" "refs/remotes/origin/${branch}"; then
    fail "$branch" "could not check out the branch"
    continue
  fi
  pushd "$wt" >/dev/null

  expected=$(git rev-parse HEAD)
  if git merge --no-ff -q --no-verify --no-gpg-sign \
    -m "Merge branch '${source_branch}' into ${branch}" \
    "refs/remotes/origin/${source_branch}" >/dev/null 2>&1; then
    head=$(git rev-parse HEAD)
    popd >/dev/null
    if git push -q --force-with-lease="refs/heads/${branch}:${expected}" origin "${head}:refs/heads/${branch}" 2>/dev/null; then
      note "merged $source_branch into $branch (${head:0:7})"
      merged=$((merged + 1))
    else
      fail "$branch" "merge succeeded but the push was rejected"
    fi
  else
    git merge --abort >/dev/null 2>&1 || true
    popd >/dev/null
    fail "$branch" "merging ${source_branch} conflicts; resolve it by hand"
  fi
  git worktree remove --force "$wt" 2>/dev/null || true
done

{
  echo "failures=$(jq -c . <<<"$failures")"
  echo "merged=$merged"
} >>"$GITHUB_OUTPUT"

echo "- release branches merged: $merged" >>"$GITHUB_STEP_SUMMARY"
