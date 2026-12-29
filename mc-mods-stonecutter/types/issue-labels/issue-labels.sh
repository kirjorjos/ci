#!/usr/bin/env bash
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

issues_from_branch() {
  local branch="$1"
  [[ "$branch" =~ ^development-issue-([0-9]+(\+[0-9]+)*)$ ]] || return 0
  tr '+' '\n' <<<"${BASH_REMATCH[1]}"
}

issues_from_body() {
  local body="$1"
  printf '%s\n' "$body" \
    | grep -oiE '\b(fixes|closes|resolves)[[:space:]]+#[0-9]+' \
    | grep -oE '[0-9]+' || true
}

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

ensure_label() {
  gh label create "$1" --repo "$REPO" --color "$2" --description "$3" --force > /dev/null
}

take_pending_off() {
  [[ -n "$PENDING_LABEL" ]] || return 0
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
