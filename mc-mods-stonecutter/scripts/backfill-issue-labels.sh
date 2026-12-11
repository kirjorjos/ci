#!/usr/bin/env bash
# Puts a consumer's existing issues on the lifecycle labels the workflow maintains, once.
#
# `types/issue-labels` only sees events from the day it lands: a branch created before it existed, or
# a pull request merged before it, left nothing behind. This reads the same decisions out of the
# repository and applies them to what is already there.
#
# For every issue it asks one question - does a commit on `development` name it, and is that commit
# in the release tag - and answers with the label that follows:
#
#   no commit, open              -> leave alone (`unaddressed` already says nothing has happened)
#   no commit, closed completed  -> `resolved`: it closed before the convention, and it is not sitting
#                                   in development's unreleased range
#   no commit, closed not planned-> leave alone
#   commit, not in the tag       -> `fixed-in-dev`, `unaddressed` off, reopened if it was closed
#   commit, in the tag           -> `resolved` (and closed, if it was open)
#
# The commit is read the way the release reads it, from the closing keywords in a commit message
# (`Fixes #<n>`, `Closes #<n>`, `Resolves #<n>`), so an issue that only ever appeared in a pull
# request title is not mistaken for a fix.
#
#   REPO=kirjorjos/Minecheck bash mc-mods-stonecutter/scripts/backfill-issue-labels.sh \
#     --repo-dir /home/kirjorjos/Projects/mc-mods/Minecheck [--tag v6.0.0] [--dry-run]
set -uo pipefail

: "${REPO:?}" "${GH_TOKEN:?}"

repo_dir=''
tag=''
dry_run=0
while (( $# > 0 )); do
  case "$1" in
    --repo-dir) repo_dir="${2-}"; shift 2 ;;
    --tag) tag="${2-}"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    *) echo "::error::unknown argument: $1"; exit 1 ;;
  esac
done

[[ -n "$repo_dir" ]] && git -C "$repo_dir" rev-parse -q --verify HEAD > /dev/null \
  || { echo "::error::--repo-dir must be a git checkout"; exit 1; }
if [[ -z "$tag" ]]; then
  tag=$(git -C "$repo_dir" tag --list 'v*' --sort=-v:refname | head -1)
fi
[[ -n "$tag" ]] || { echo "::error::$repo_dir has no release tag to compare against"; exit 1; }
git -C "$repo_dir" rev-parse -q --verify "refs/tags/$tag" > /dev/null \
  || { echo "::error::$repo_dir has no tag $tag"; exit 1; }

echo "$REPO: comparing against $tag ($(git -C "$repo_dir" rev-parse --short "$tag"))"

# issue number -> the newest commit on development that closes it. One pass over the log: the messages
# are the record, and reading them here rather than per issue keeps a 150-issue backfill quick.
if ! fixes=$(
  python3 - "$repo_dir" <<'PY'
import re
import subprocess
import sys

repo = sys.argv[1]
out = subprocess.run(
    ["git", "-C", repo, "log", "--format=%H%x1f%B%x1e", "origin/development"],
    capture_output=True, text=True, check=True,
).stdout
closing = re.compile(r"^(?:Fixes|Closes|Resolves) #(\d+)$", re.MULTILINE)
seen = {}
for record in out.split("\x1e"):
    record = record.strip("\n")
    if not record:
        continue
    sha, _, body = record.partition("\x1f")
    for match in closing.finditer(body):
        seen.setdefault(int(match.group(1)), sha)
for number in sorted(seen):
    print(f"{number}\t{seen[number]}")
PY
); then
  echo "::error::could not read the commits on development"
  exit 1
fi

# Whether a commit is shipped is asked of git once per commit: reaching a release tag is the only
# thing that makes a fix "resolved".
declare -A shipped=()
is_shipped() {
  local sha="$1"
  if [[ -z "${shipped[$sha]+x}" ]]; then
    if git -C "$repo_dir" merge-base --is-ancestor "$sha" "$tag"; then
      shipped[$sha]=yes
    else
      shipped[$sha]=no
    fi
  fi
  [[ "${shipped[$sha]}" == 'yes' ]]
}

if ! listing=$(gh issue list --repo "$REPO" --state all --limit 1000 \
  --json number,state,stateReason \
  --jq '.[] | "\(.number)\t\(.state)\t\(.stateReason // "")"'); then
  echo "::error::could not list the issues of $REPO"
  exit 1
fi
if [[ -z "$listing" ]]; then
  echo "$REPO lists no issues; nothing to backfill"
  exit 0
fi

if (( ! dry_run )); then
  for label in "fixed-in-dev|0e8a16|Fixed on development; ships with the next release" \
               "resolved|8250df|Fixed and shipped; the issue closed at its release"; do
    IFS='|' read -r name colour description <<<"$label"
    gh label create "$name" --repo "$REPO" --color "$colour" --description "$description" --force \
      > /dev/null || { echo "::error::could not create the $name label"; exit 1; }
  done
fi

edit() { # number, and the arguments for gh issue edit
  local number="$1"
  shift
  if (( dry_run )); then
    echo "  would: gh issue edit $number $*"
    return 0
  fi
  if ! gh issue edit "$number" --repo "$REPO" "$@" > /dev/null; then
    echo "::error::$REPO#$number: could not apply $*"
    return 1
  fi
}

drop_label() { # number, label
  (( dry_run )) && { echo "  would: gh issue edit $1 --remove-label $2"; return 0; }
  # An issue that never carried the label is not an error.
  gh issue edit "$1" --repo "$REPO" --remove-label "$2" > /dev/null 2>&1 || true
}

left_alone=0
fixed=0
required=0
while IFS=$'\t' read -r number state reason; do
  [[ -n "$number" ]] || continue
  # `gh` reports OPEN/CLOSED and COMPLETED/NOT_PLANNED in caps; one case here, not two.
  state=$(tr '[:upper:]' '[:lower:]' <<<"$state")
  reason=$(tr '[:lower:]' '[:upper:]' <<<"$reason")

  # A not-planned close is a decision, not a missing fix: hand-filed duplicates, scope calls and the
  # issues a mis-firing closer took out are left exactly as they are.
  if [[ "$state" == 'closed' && "$reason" == 'NOT_PLANNED' ]]; then
    left_alone=$(( left_alone + 1 ))
    continue
  fi

  sha=$(awk -v n="$number" -F'\t' '$1 == n { print $2; exit }' <<<"$fixes")

  if [[ -n "$sha" ]] && is_shipped "$sha"; then
    echo "#$number ($state): shipped in $tag by ${sha:0:7}"
    edit "$number" --add-label resolved || exit 1
    drop_label "$number" fixed-in-dev
    # A closed issue has had something happen to it, whatever its history says.
    drop_label "$number" unaddressed
    if [[ "$state" == 'open' ]]; then
      if (( dry_run )); then
        echo "  would: gh issue close $number --reason completed"
      else
        gh issue close "$number" --repo "$REPO" --reason completed > /dev/null || exit 1
      fi
    fi
    required=$(( required + 1 ))
    continue
  fi

  if [[ -n "$sha" ]]; then
    echo "#$number ($state): on development in ${sha:0:7}, not in $tag"
    edit "$number" --add-label fixed-in-dev || exit 1
    drop_label "$number" unaddressed
    if [[ "$state" == 'closed' && "$reason" != 'NOT_PLANNED' ]]; then
      if (( dry_run )); then
        echo "  would: gh issue reopen $number"
      else
        gh issue reopen "$number" --repo "$REPO" > /dev/null || exit 1
      fi
    fi
    fixed=$(( fixed + 1 ))
    continue
  fi

      if [[ "$state" == 'closed' && "$reason" == 'COMPLETED' ]]; then
    echo "#$number (closed): no closing commit, the oldest shape there is"
    edit "$number" --add-label resolved || exit 1
    drop_label "$number" unaddressed
    required=$(( required + 1 ))
    continue
  fi

  # Open with no commit, or closed as not planned: the labels it has already say the truth.
  left_alone=$(( left_alone + 1 ))
done <<<"$listing"

echo "### $REPO lifecycle labels"
echo "- left alone: $left_alone"
echo "- fixed-in-dev: $fixed"
echo "- resolved: $required"
if (( dry_run )); then
  echo "- dry run: nothing was written"
fi
exit 0
