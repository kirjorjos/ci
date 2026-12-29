#!/usr/bin/env bash
set -euo pipefail

: "${REPO:?}" "${ISSUE_NUMBER:?}" "${COMMENT_BODY-}"
CONFIRM_PREFIX="${CONFIRM_PREFIX:-Confirmed in }"
ALLOWED_ASSOCIATIONS="${ALLOWED_ASSOCIATIONS:-OWNER, MEMBER, COLLABORATOR}"
VERSION_RE='^[0-9]+(\.[0-9]+){1,2}$'
CLEAR_LABEL="${CLEAR_LABEL-unaddressed}"

applied=''
skipped=''

emit() {
  {
    echo "versions=${applied}"
    echo "skipped=${skipped}"
  } >> "${GITHUB_OUTPUT:-/dev/null}"
}

if [[ ",${ALLOWED_ASSOCIATIONS// /}," != *",${AUTHOR_ASSOCIATION-},"* ]]; then
  echo "${AUTHOR_ASSOCIATION:-NONE} may not confirm a version; ignoring the comment"
  emit
  exit 0
fi

first_line=$(sed -n '1p' <<<"$COMMENT_BODY" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
line_lower=$(tr '[:upper:]' '[:lower:]' <<<"$first_line")
prefix_lower=$(tr '[:upper:]' '[:lower:]' <<<"$CONFIRM_PREFIX")
if [[ "$line_lower" != "$prefix_lower"* ]]; then
  echo "comment does not start with '$CONFIRM_PREFIX'; ignoring it"
  emit
  exit 0
fi
list="${first_line:${#CONFIRM_PREFIX}}"

issue=$(gh api "repos/$REPO/issues/$ISSUE_NUMBER") || {
  echo "::error::cannot read $REPO#$ISSUE_NUMBER"
  exit 1
}
if jq -e 'has("pull_request")' <<<"$issue" > /dev/null; then
  echo "$REPO#$ISSUE_NUMBER is a pull request; confirmations apply to issues"
  emit
  exit 0
fi
if [[ "$(jq -r '.state // ""' <<<"$issue")" != 'open' ]]; then
  echo "$REPO#$ISSUE_NUMBER is not open; nothing to label"
  emit
  exit 0
fi

requested=()
while IFS= read -r token; do
  [[ -n "$token" ]] && requested+=("$token")
done < <(tr ',' '\n' <<<"$list" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
if (( ${#requested[@]} == 0 )); then
  echo "comment names no version; nothing to do"
  emit
  exit 0
fi

if [[ -n "${VERSIONS-}" ]]; then
  known=$(tr ',' '\n' <<<"$VERSIONS" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | awk 'NF && !seen[$0]++' | sort)
else
  known=$(gh api "repos/$REPO/contents/versions.json" -H "Accept: application/vnd.github.raw" \
    | jq -r '.versions[]?' | awk -F: 'NF >= 2 { print $2 }' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sort -u || true)
fi
if [[ -z "$known" ]]; then
  echo "::error::$REPO has no versions.json node list and no versions input was given"
  exit 1
fi

for version in "${requested[@]}"; do
  [[ "$version" =~ $VERSION_RE ]] || {
    skipped="$skipped $version"
    continue
  }
  if ! grep -qxF -- "$version" <<<"$known"; then
    skipped="$skipped $version"
    continue
  fi
  gh label create "versions/$version" --repo "$REPO" --color 1D76DB \
    --description "Affects Minecraft $version" --force > /dev/null
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --add-label "versions/$version" > /dev/null
  applied="$applied $version"
done

applied="${applied# }"
skipped="${skipped# }"

if [[ -n "$applied" && -n "$CLEAR_LABEL" ]]; then
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --remove-label "$CLEAR_LABEL" > /dev/null 2>&1 || true
fi

echo "#$ISSUE_NUMBER confirmed on ${applied:-nothing}${skipped:+ (skipped: $skipped)}"
{
  echo "### Confirmed versions"
  echo
  if [[ -n "$applied" ]]; then
    echo "Applied: ${applied}"
  else
    echo "Applied: none"
  fi
  if [[ -n "$skipped" ]]; then
    echo
    echo "Skipped (no node in \`versions.json\`): ${skipped}"
  fi
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
emit
