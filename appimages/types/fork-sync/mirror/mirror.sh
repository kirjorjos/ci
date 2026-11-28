#!/usr/bin/env bash
# Mirrors every branch and tag of an upstream repository into this fork, replaying upstream's new
# commits on top of whatever the fork already carries.
#
# Why replay upstream onto the fork instead of rebasing the fork onto upstream: a custom commit that
# never moves can only conflict with an upstream commit that genuinely touches it. Replaying is the
# same placement problem `git fixlast` solves: try the normal apply, fall back to a zero-context
# positional apply, and refuse rather than guess when the removed lines occur more than once.
#
# State lives in one file on the default branch so mirrored release and topic branches stay clean:
#
#   .github/upstream-sync.json
#   { "upstream": "...", "branches": {"<branch>": {"upstream_sha", "fork_sha", "map"}},
#     "tags": {"<tag>": "<fork sha>"}, "seen_tags": ["<tag>"] }
#
# "map" (upstream sha -> replayed sha) is kept only for release branches, where tags are cut.
#
# Environment: GH_TOKEN (for gh), GITHUB_OUTPUT, GITHUB_STEP_SUMMARY.
set -euo pipefail

: "${GITHUB_OUTPUT:=/dev/null}"
: "${GITHUB_STEP_SUMMARY:=/dev/null}"

config=${APPIMAGE_FORK_SYNC_CONFIG:-.github/appimage-fork-sync.json}
state_path=.github/upstream-sync.json
bot_name="github-actions[bot]"
bot_email="41898282+github-actions[bot]@users.noreply.github.com"

cd "$(git rev-parse --show-toplevel)"

die() { echo "::error::$*" >&2; exit 1; }
note() { echo "$*" >&2; }
summary() { echo "$*" >>"$GITHUB_STEP_SUMMARY"; }

[[ -f $config ]] || die "missing $config"
cfg() { jq -er "$1" "$config"; }

upstream=$(cfg .upstream)
upstream_url=$(jq -r '.upstream_url // empty' "$config")
[[ -n $upstream_url ]] || upstream_url="https://github.com/${upstream}.git"
source_branch=$(cfg '.source_branch // "develop"')
prerelease_re=$(cfg '.prerelease_pattern // "-(pre|rc|beta|alpha)[0-9]*$"')

git config user.name "$bot_name"
git config user.email "$bot_email"

git remote remove upstream 2>/dev/null || true
git remote add upstream "$upstream_url"
# Tags live in their own namespace: a replayed tag has the same name as upstream's but points at a
# different commit, so fetching them into refs/tags would collide with the tags this job creates.
git fetch --prune --quiet upstream \
  '+refs/heads/*:refs/remotes/upstream/*' \
  '+refs/tags/*:refs/remotes/upstream-tags/*'
git fetch --prune --quiet origin '+refs/heads/*:refs/remotes/origin/*'

default_branch=$(git rev-parse --abbrev-ref HEAD)
[[ $default_branch == HEAD ]] && default_branch=$source_branch

failures='[]'
fail() {
  local what=$1 reason=$2
  note "::warning::$what: $reason"
  summary "- **$what** — $reason"
  failures=$(jq -c --arg b "$what" --arg r "$reason" '. + [{branch: $b, reason: $r}]' <<<"$failures")
}

# --- state -----------------------------------------------------------------

old_state='{}'
if git cat-file -e "refs/remotes/origin/${default_branch}:${state_path}" 2>/dev/null; then
  old_state=$(git show "refs/remotes/origin/${default_branch}:${state_path}")
fi
first_run=0
[[ $(jq 'has("branches")' <<<"$old_state") == true ]] || first_run=1
seen_tags=$(jq -c '.seen_tags // []' <<<"$old_state")
known_tags=$(jq -c '.tags // {}' <<<"$old_state")

# --- replay helpers --------------------------------------------------------

new_sha=''
replay_error=''

# Prints "<hunk> <occurrences>" per hunk of a -U0 patch against one file's content.
hunk_counts() {
  awk '
  NR == FNR {
    if ($0 ~ /^@@/) { h++; rem[h] = 0; next }
    if (h == 0 || $0 ~ /^\\/) next
    if (substr($0, 1, 1) == "-") pre[h, ++rem[h]] = substr($0, 2)
    next
  }
  { line[++n] = $0 }
  END {
    for (i = 1; i <= h; i++) {
      k = rem[i] + 0
      if (k == 0) { print i, "add"; continue }
      c = 0
      for (s = 1; s <= n - k + 1; s++) {
        hit = 1
        for (j = 1; j <= k; j++)
          if (line[s + j - 1] != pre[i, j]) { hit = 0; break }
        if (hit) c++
      }
      print i, c
    }
  }' "$1" "$2"
}

# True when a zero-context hunk could land in more than one place in its file. Checked before the
# patch is applied, against the file as it stands now.
placement_ambiguous() {
  local parent=$1 commit=$2 file file_patch content count
  while IFS= read -r file; do
    [[ -f $file ]] || continue
    file_patch=$(mktemp)
    content=$(mktemp)
    git diff --binary -U0 "$parent" "$commit" -- "$file" >"$file_patch"
    cat "$file" >"$content"
    while read -r _ count; do
      case $count in
        1 | 0 | add | *[!0-9]*) continue ;;
        *) rm -f "$file_patch" "$content"; return 0 ;;
      esac
    done < <(hunk_counts "$file_patch" "$content")
    rm -f "$file_patch" "$content"
  done < <(git diff --name-only "$parent" "$commit")
  return 1
}

# Applies the commit's own diff to the worktree and index. Context first, then a positional apply.
apply_patch() {
  local commit=$1 parent patch0
  parent=$(git rev-parse "$commit^")
  if git diff --binary "$parent" "$commit" | git apply --index --whitespace=nowarn 2>/dev/null; then
    return 0
  fi
  git reset -q --hard HEAD
  if placement_ambiguous "$parent" "$commit"; then
    replay_error="the change lands in more than one place in $(git rev-parse --short "$commit")"
    return 2
  fi
  patch0=$(mktemp)
  git diff --binary -U0 "$parent" "$commit" >"$patch0"
  if ! git apply --index --unidiff-zero --whitespace=nowarn "$patch0" 2>/dev/null; then
    rm -f "$patch0"
    return 1
  fi
  rm -f "$patch0"
  return 0
}

# Finds the commit on this branch that replayed an upstream commit from an earlier run. Replayed
# commits keep upstream's author, author date and subject, which is enough to identify them.
find_replayed() {
  local upstream_commit=$1 key candidate
  key=$(git show -s --format='%an%x09%aI%x09%s' "$upstream_commit")
  while IFS= read -r candidate; do
    if [[ $(git show -s --format='%an%x09%aI%x09%s' "$candidate") == "$key" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done < <(git rev-list HEAD)
  return 1
}

# Recreates a merge commit from its own parents (already remapped) with a fresh merge tree.
replay_merge() {
  local commit=$1 p1 p2 tree msg
  local up1 up2
  up1=$(git rev-parse "$commit^1")
  up2=$(git rev-parse "$commit^2")
  p1=${rewritten[$up1]:-}
  [[ -n $p1 ]] || p1=$(jq -r --arg s "$up1" '.[$s] // empty' <<<"$global_map")
  [[ -n $p1 ]] || p1=$(find_replayed "$up1" || true)
  [[ -n $p1 ]] || p1=$up1
  p2=${rewritten[$up2]:-}
  [[ -n $p2 ]] || p2=$(jq -r --arg s "$up2" '.[$s] // empty' <<<"$global_map")
  [[ -n $p2 ]] || p2=$(find_replayed "$up2" || true)
  [[ -n $p2 ]] || p2=$up2
  if ! tree=$(git merge-tree --write-tree --no-messages "$p1" "$p2"); then
    replay_error="merge $(git rev-parse --short "$commit") does not merge cleanly"
    return 1
  fi
  msg=$(git show -s --format=%B "$commit")
  printf '%s\n' "$msg" |
    GIT_AUTHOR_NAME="$(git show -s --format=%an "$commit")" \
      GIT_AUTHOR_EMAIL="$(git show -s --format=%ae "$commit")" \
      GIT_AUTHOR_DATE="$(git show -s --format=%aI "$commit")" \
      GIT_COMMITTER_NAME="$(git show -s --format=%cn "$commit")" \
      GIT_COMMITTER_EMAIL="$(git show -s --format=%ce "$commit")" \
      GIT_COMMITTER_DATE="$(git show -s --format=%cI "$commit")" \
      git commit-tree "$tree" -p "$p1" -p "$p2"
}

# Replays one commit onto the worktree's HEAD; sets new_sha or replay_error.
replay_commit() {
  local commit=$1 parents
  parents=$(git rev-list --parents -n1 "$commit" | awk '{print NF-1}')

  if (( parents > 1 )); then
    if ! new_sha=$(replay_merge "$commit"); then
      return 1
    fi
    git reset -q --hard "$new_sha"
    return 0
  fi

  if GIT_COMMITTER_NAME="$(git show -s --format=%cn "$commit")" \
    GIT_COMMITTER_EMAIL="$(git show -s --format=%ce "$commit")" \
    GIT_COMMITTER_DATE="$(git show -s --format=%cI "$commit")" \
    git cherry-pick --no-gpg-sign "$commit" >/dev/null 2>&1; then
    new_sha=$(git rev-parse HEAD)
    return 0
  fi
  git cherry-pick --abort >/dev/null 2>&1 || git reset -q --hard HEAD

  if apply_patch "$commit"; then
    GIT_AUTHOR_NAME="$(git show -s --format=%an "$commit")" \
      GIT_AUTHOR_EMAIL="$(git show -s --format=%ae "$commit")" \
      GIT_AUTHOR_DATE="$(git show -s --format=%aI "$commit")" \
      GIT_COMMITTER_NAME="$(git show -s --format=%cn "$commit")" \
      GIT_COMMITTER_EMAIL="$(git show -s --format=%ce "$commit")" \
      GIT_COMMITTER_DATE="$(git show -s --format=%cI "$commit")" \
      git commit -q --no-verify --no-gpg-sign -m "$(git show -s --format=%B "$commit")"
    new_sha=$(git rev-parse HEAD)
    return 0
  fi
  [[ -n $replay_error ]] || replay_error="the change does not apply to $(git rev-parse --short "$commit")"
  return 1
}

# --- branches --------------------------------------------------------------

worktrees=()
cleanup() {
  local w
  for w in "${worktrees[@]:-}"; do
    [[ -n $w ]] && git worktree remove --force "$w" 2>/dev/null || true
  done
}
trap cleanup EXIT

declare -A rewritten=()
branch_state='{}'
this_run='[]'
replayed_map='{}'
pushed=0
rewrites=0

mapfile -t branches < <(
  git for-each-ref --format='%(refname:short)' refs/remotes/upstream |
    sed 's|^upstream/||' | grep -v '^HEAD$' | sort
)

for branch in "${branches[@]}"; do
  upstream_ref="refs/remotes/upstream/${branch}"
  upstream_tip=$(git rev-parse "$upstream_ref")
  fork_ref="refs/remotes/origin/${branch}"
  fork_tip=$(git rev-parse -q --verify "$fork_ref" || true)
  wt=$(mktemp -d)
  worktrees+=("$wt")

  note "== $branch ($(git rev-parse --short "$upstream_tip"))"

  if [[ -z $fork_tip ]]; then
    git worktree add --detach --quiet "$wt" "$upstream_ref"
  else
    git worktree add --detach --quiet "$wt" "$fork_ref"
  fi
  pushd "$wt" >/dev/null

  consumed=''
  branch_map='{}'
  if [[ $first_run == 0 ]]; then
    consumed=$(jq -r --arg b "$branch" '.branches[$b].upstream_sha // empty' <<<"$old_state")
    branch_map=$(jq -c --arg b "$branch" '.branches[$b].map // {}' <<<"$old_state")
  fi
  if [[ -z $consumed ]]; then
    if [[ -n $fork_tip ]]; then
      consumed=$(git merge-base "$upstream_ref" HEAD || true)
    fi
    [[ -n $consumed ]] || consumed=$upstream_tip
  fi

  # Every commit this fork has already replayed anywhere, so a merge on one branch can point at the
  # copy another branch already has instead of duplicating upstream history.
  global_map=$(jq -c '[.branches[]?.map // {}] | add // {}' <<<"$old_state")
  global_map=$(jq -c --argjson run "$replayed_map" '. + $run' <<<"$global_map")

  mapfile -t commits < <(git rev-list --reverse --topo-order "${consumed}..${upstream_ref}")

  # Upstream's merges carry history one of our branches may already hold. Replaying those commits
  # again would create a second, hash-different copy and make the develop-to-release merge conflict
  # for no reason, so they are skipped and the merge points at the existing copy.
  declare -A covered=()
  for commit in "${commits[@]:-}"; do
    [[ -n $commit ]] || continue
    [[ $(git rev-list --parents -n1 "$commit" | awk '{print NF-1}') -gt 1 ]] || continue
    while IFS= read -r parent; do
      [[ -n $parent ]] || continue
      jq -e --arg s "$parent" 'has($s)' <<<"$global_map" >/dev/null || continue
      while IFS= read -r ancestor; do
        covered["$ancestor"]=1
      done < <(git rev-list "$parent" --not "$consumed")
    done < <(git rev-list --parents -n1 "$commit" | cut -d' ' -f3-)
  done

  ok=1
  failed_commit=''
  for commit in "${commits[@]:-}"; do
    [[ -n $commit ]] || continue
    if [[ -n ${covered[$commit]:-} ]]; then
      reused=$(jq -r --arg s "$commit" '.[$s] // empty' <<<"$global_map")
      [[ -n $reused ]] && rewritten["$commit"]=$reused
      note "  $(git rev-parse --short "$commit") is already replayed elsewhere; reusing it"
      continue
    fi
    if ! replay_commit "$commit"; then
      ok=0
      failed_commit="$(git rev-parse --short "$commit") $(git show -s --format=%s "$commit")"
      break
    fi
    rewritten["$commit"]=$new_sha
    this_run=$(jq -c --arg s "$commit" '. + [$s]' <<<"$this_run")
    replayed_map=$(jq -c --arg u "$commit" --arg f "$new_sha" '. + {($u): $f}' <<<"$replayed_map")
    branch_map=$(jq -c --arg u "$commit" --arg f "$new_sha" '. + {($u): $f}' <<<"$branch_map")
    note "  replayed $(git rev-parse --short "$commit") -> ${new_sha:0:7}"
  done

  if (( ! ok )); then
    popd >/dev/null
    fail "$branch" "could not replay $failed_commit: ${replay_error:-unknown error}"
    continue
  fi

  head=$(git rev-parse HEAD)
  popd >/dev/null

  if [[ -n $fork_tip && $head == "$fork_tip" ]]; then
    branch_state=$(jq -c --arg b "$branch" --arg u "$upstream_tip" --arg f "$head" --argjson m "$branch_map" \
      '. + {($b): {upstream_sha: $u, fork_sha: $f, map: $m}}' <<<"$branch_state")
    note "  already up to date"
    continue
  fi

  if [[ -n $fork_tip ]] && ! git merge-base --is-ancestor "$fork_tip" "$head"; then
    note "  upstream rewrote $branch; force-updating"
    summary "- **$branch** — upstream rewrote this branch; force-updated"
    rewrites=$((rewrites + 1))
  fi
  if ! git push -q --force-with-lease="refs/heads/${branch}:${fork_tip}" origin "$head:refs/heads/${branch}"; then
    fail "$branch" "push rejected (the branch moved during the run?)"
    continue
  fi
  note "  pushed $branch -> ${head:0:7}"
  pushed=$((pushed + 1))
  branch_state=$(jq -c --arg b "$branch" --arg u "$upstream_tip" --arg f "$head" --argjson m "$branch_map" \
    '. + {($b): {upstream_sha: $u, fork_sha: $f, map: $m}}' <<<"$branch_state")
done

# Branches upstream retired are retired here too, except the default branch and anything the fork
# moved past upstream on its own (which the state would no longer describe).
mapfile -t origin_branches < <(
  git for-each-ref --format='%(refname:short)' refs/remotes/origin | sed 's|^origin/||' | grep -v '^HEAD$'
)
for branch in "${origin_branches[@]}"; do
  [[ $branch == "$default_branch" ]] && continue
  if git rev-parse -q --verify "refs/remotes/upstream/${branch}" >/dev/null; then
    continue
  fi
  if git push -q origin ":refs/heads/${branch}"; then
    note "deleted $branch (upstream no longer has it)"
    summary "- **$branch** — deleted (upstream no longer has it)"
    branch_state=$(jq -c --arg b "$branch" 'del(.[$b])' <<<"$branch_state")
  else
    fail "$branch" "upstream deleted this branch but the fork could not be updated"
  fi
done

# --- tags ------------------------------------------------------------------

# Upstream's tag objects against the replayed commits, and the fork's existing tags.
tag_map=$replayed_map
for b in $(jq -r 'keys[]' <<<"$branch_state"); do
  tag_map=$(jq -c --argjson m "$(jq -r --arg b "$b" '.[$b].map // {}' <<<"$branch_state")" '. + $m' <<<"$tag_map")
done
existing_tags=$(
  git ls-remote --tags --refs origin | awk '{print $2}' | sed 's|^refs/tags/||' | sort
)

mapfile -t upstream_tags < <(
  git for-each-ref --format='%(refname:short)' refs/remotes/upstream-tags | sed 's|^upstream-tags/||'
)
tag_targets="$(
  for tag in "${upstream_tags[@]}"; do
    if grep -Fxq "$tag" <<<"$existing_tags"; then
      continue
    fi
    printf '%s\t%s\n' "$tag" "$(git rev-parse "refs/remotes/upstream-tags/${tag}^{commit}")"
  done
)"

created='[]'
newly_seen='[]'
while IFS=$'\t' read -r tag tag_sha; do
  [[ -n $tag ]] || continue
  newly_seen=$(jq -c --arg t "$tag" '. + [$t]' <<<"$newly_seen")
  target=$(jq -r --arg s "$tag_sha" '.[$s] // empty' <<<"$tag_map")
  if [[ -z $target ]]; then
    # Historical tag: mirrored exactly, same commit and tree, no custom change retrofitted.
    if git push -q origin "refs/remotes/upstream-tags/${tag}:refs/tags/${tag}" 2>/dev/null; then
      note "mirrored tag $tag (verbatim)"
    else
      fail "tag:$tag" "could not mirror tag"
    fi
    continue
  fi
  git tag -f "$tag" "$target" >/dev/null 2>&1 || true
  if git push -q -f origin "refs/tags/${tag}" 2>/dev/null; then
    created=$(jq -c --arg t "$tag" --arg s "$target" --arg u "$tag_sha" \
      '. + [{tag: $t, sha: $s, upstream_sha: $u}]' <<<"$created")
    known_tags=$(jq -c --arg t "$tag" --arg s "$target" '. + {($t): $s}' <<<"$known_tags")
    note "created tag $tag -> ${target:0:7}"
  else
    fail "tag:$tag" "could not create the replayed tag"
  fi
done <<<"$tag_targets"

seen_tags=$(jq -c --argjson new "$newly_seen" '. + $new | unique' <<<"$seen_tags")

# --- state -----------------------------------------------------------------

new_state=$(
  jq -n --arg upstream "$upstream" --argjson branches "$branch_state" \
    --argjson tags "$known_tags" --argjson seen "$seen_tags" \
    '{upstream: $upstream, branches: $branches, tags: $tags, seen_tags: $seen}'
)

# The default branch's recorded tip is the tip this run started from, and committing the state moves
# it past that, so leaving it in the comparison would make every run see a change and commit again
# forever. It is descriptive only (nothing reads it back); compare without it.
state_signature() { jq -S -c --arg b "$default_branch" 'del(.branches[$b].fork_sha)' <<<"$1"; }

if [[ $(state_signature "$new_state") != $(state_signature "$old_state") ]]; then
  git fetch --quiet origin "refs/heads/${default_branch}:refs/remotes/origin/${default_branch}"
  git checkout -q -B "$default_branch" "refs/remotes/origin/${default_branch}"
  mkdir -p "$(dirname "$state_path")"
  jq -S . <<<"$new_state" >"$state_path"
  git add "$state_path"
  git commit -q --no-verify --no-gpg-sign -m "chore: record upstream sync $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if ! git push -q origin "HEAD:refs/heads/${default_branch}"; then
    fail "state" "pushing $state_path failed"
  else
    note "recorded sync state"
  fi
fi

# --- build candidates ------------------------------------------------------

# Only tags this run created for the first time are built. The first run backfills tags and records
# them as seen, so a fresh fork never tries to build 59 historical releases.
candidates='[]'
if (( first_run == 0 )); then
  while IFS=$'\t' read -r tag sha upstream_sha; do
    [[ -n $tag ]] || continue
    # Only tags whose own upstream commit was replayed in this run: a tag pushed later onto already
    # replayed history is not a new release, and an old branch mirrored for the first time must not
    # queue its whole tag history.
    if ! jq -e --arg s "$upstream_sha" 'index($s) != null' <<<"$this_run" >/dev/null; then
      continue
    fi
    if [[ $tag =~ $prerelease_re ]]; then
      note "$tag is a prerelease; mirrored only"
      continue
    fi
    candidates=$(jq -c --arg t "$tag" --arg s "$sha" '. + [{tag: $t, sha: $s}]' <<<"$candidates")
  done < <(jq -r '.[] | [.tag, .sha, .upstream_sha] | @tsv' <<<"$created")
else
  note "first run: mirrored branches and tags, recorded state, no builds"
fi

{
  echo "candidates=$(jq -c . <<<"$candidates")"
  echo "failures=$(jq -c . <<<"$failures")"
} >>"$GITHUB_OUTPUT"

{
  echo "## AppImage fork sync"
  echo
  echo "- branches pushed: $pushed"
  echo "- upstream rewrites followed: $rewrites"
  echo "- tags created: $(jq 'length' <<<"$created")"
  echo "- builds queued: $(jq 'length' <<<"$candidates")"
  if [[ $(jq 'length' <<<"$failures") -gt 0 ]]; then
    echo "- failures: $(jq 'length' <<<"$failures")"
  fi
} >>"$GITHUB_STEP_SUMMARY"
