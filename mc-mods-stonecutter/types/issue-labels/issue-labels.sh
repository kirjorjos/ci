#!/usr/bin/env bash
# Applies the labels that say where an issue is in its life.
#
# `unaddressed` means "nothing has happened to this issue yet". A branch named `development-issue-<n>`
# is the first thing that happens to it, so the push that creates that branch takes the tag off - and
# the pull request opening for it says the same thing again, because a pull request can be retargeted
# and its body names an issue the branch name does not.
#
# The merge into `development` is what makes the fix real without shipping it, so that is when the
# issue is marked `fixed-in-dev`. The last step - closing the issue with `resolved` - belongs to the
# release that carries the fix to `main`, and lives in release.yml: a promotion merge is not a pull
# request event this type could see.
#
# Every number is resolved and checked before anything is written, so a branch that names a pull
# request's number or nothing at all cannot label the wrong thing: it warns, and the rest proceeds.
set -euo pipefail

: "${REPO:?}" "${MODE:?}"
BRANCH="${BRANCH-}"
PR_BODY="${PR_BODY-}"
PENDING_LABEL="${PENDING_LABEL-unaddressed}"
FIXED_LABEL="${FIXED_LABEL-fixed-in-dev}"

ISSUE_NUMBER="${ISSUE_NUMBER-}"

case "$MODE" in
  branch | merged | closed) ;;
  *)
    echo "::error::unknown mode: $MODE (expected branch, merged or closed)"
    exit 1
    ;;
esac

# A branch names the issues it carries: development-issue-42, and development-issue-42+57 for work
# that closes two. Anything else names nothing - a work branch that skipped the convention is caught
# by the pull-request rules, not here.
issues_from_branch() {
  local branch="$1"
  [[ "$branch" =~ ^development-issue-([0-9]+(\+[0-9]+)*)$ ]] || return 0
  tr '+' '\n' <<<"${BASH_REMATCH[1]}"
}

# A pull request body names them too, in the closing keywords the merge reads.
issues_from_body() {
  local body="$1"
  printf '%s\n' "$body" \
    | grep -oiE '\b(fixes|closes|resolves)[[:space:]]+#[0-9]+' \
    | grep -oE '[0-9]+' || true
}

# A close names its issue instead of shipping a branch to read it from.
if [[ -n "$ISSUE_NUMBER" ]]; then
  issues=("$ISSUE_NUMBER")
else
  mapfile -t issues < <(
    {
      issues_from_branch "$BRANCH"
      issues_from_body "$PR_BODY"
    } | awk 'NF && !seen[$0]++'
  )
fi

if (( ${#issues[@]} == 0 )); then
  echo "no issue named by '$BRANCH' or the pull request body; nothing to label"
  exit 0
fi

ensure_label() { # name, colour, description
  gh label create "$1" --repo "$REPO" --color "$2" --description "$3" --force > /dev/null
}

take_pending_off() { # issue number
  [[ -n "$PENDING_LABEL" ]] || return 0
  # An issue that never carried the tag is not an error: CI may have taken it off already.
  gh issue edit "$1" --repo "$REPO" --remove-label "$PENDING_LABEL" > /dev/null 2>&1 || true
}

touched=''
for n in "${issues[@]}"; do
  if ! issue=$(gh api "repos/$REPO/issues/$n" 2>/dev/null); then
    echo "::warning::$REPO#$n is named here but no such issue exists; nothing to label"
    continue
  fi
  if jq -e 'has("pull_request")' <<<"$issue" > /dev/null; then
    echo "::warning::$REPO#$n is a pull request, not an issue; nothing to label"
    continue
  fi
  state=$(jq -r '.state // "unknown"' <<<"$issue")

  case "$MODE" in
    merged)
      ensure_label "$FIXED_LABEL" 0e8a16 'Fixed on development; ships with the next release'
      gh issue edit "$n" --repo "$REPO" --add-label "$FIXED_LABEL" > /dev/null
      take_pending_off "$n"
      echo "#$n ($state) is fixed on development: $FIXED_LABEL"
      ;;
    closed)
      take_pending_off "$n"
      echo "#$n ($state) is closed: $PENDING_LABEL removed"
      ;;
    *)
      take_pending_off "$n"
      echo "#$n ($state) has a branch: $PENDING_LABEL removed"
      ;;
  esac
  touched+=" $n"
done

echo "issues=${touched# }" >> "${GITHUB_OUTPUT:-/dev/null}"
