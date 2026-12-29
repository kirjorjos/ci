#!/usr/bin/env bash
set -euo pipefail

: "${REPO:?}" "${ISSUE_NUMBER:?}"
FIELD="${FIELD:-Affected Minecraft versions}"
VERSION_RE='^[0-9]+(\.[0-9]+){1,2}$'
NO_TEST_VERSIONS="${NO_TEST_VERSIONS-docs,metadata}"
MARKER="${MARKER:-<!-- minecheck-version-check -->}"
LABEL_ON_OPEN="${LABEL_ON_OPEN-unaddressed}"

closed=false
labelled=''

fail() {
  echo "::error::$*"
  exit 1
}

issue=$(gh api "repos/$REPO/issues/$ISSUE_NUMBER") || fail "cannot read $REPO#$ISSUE_NUMBER"

if jq -e 'has("pull_request")' <<<"$issue" > /dev/null; then
  echo "$REPO#$ISSUE_NUMBER is a pull request; the version check does not apply"
  exit 0
fi
if [[ "$(jq -r '.state // ""' <<<"$issue")" != 'open' ]]; then
  echo "$REPO#$ISSUE_NUMBER is $(jq -r '.state // "unknown"' <<<"$issue"); nothing to check"
  exit 0
fi

if [[ -n "$LABEL_ON_OPEN" && "${EVENT_ACTION-}" == 'opened' ]]; then
  gh label create "$LABEL_ON_OPEN" --repo "$REPO" --color fbca04 \
    --description 'Nothing has happened to this issue yet' --force > /dev/null
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --add-label "$LABEL_ON_OPEN" > /dev/null
fi

post_comment() {
  local body="$1" existing
  body=$(printf '%s\n\n%s' "$MARKER" "$body")
  existing=$(gh api "repos/$REPO/issues/$ISSUE_NUMBER/comments?per_page=100" --paginate \
    | jq -r --arg m "$MARKER" '.[] | select((.body // "") | contains($m)) | .id' | head -1 || true)
  if [[ -n "$existing" ]]; then
    gh api -X PATCH "repos/$REPO/issues/comments/$existing" -f body="$body" > /dev/null
  else
    gh api -X POST "repos/$REPO/issues/$ISSUE_NUMBER/comments" -f body="$body" > /dev/null
  fi
}

body_text=$(jq -r '.body // ""' <<<"$issue")
heading_found=$(awk -v want="### $FIELD" '
  BEGIN { target = tolower(want) }
  {
    line = $0
    sub(/^[ \t]+/, "", line)
    sub(/[ \t]+$/, "", line)
    if (tolower(line) == target) { print "yes"; exit }
  }
' <<<"$body_text")
value=$(awk -v want="### $FIELD" '
  BEGIN { target = tolower(want) }
  {
    line = $0
    sub(/^[ \t]+/, "", line)
    sub(/[ \t]+$/, "", line)
    lower = tolower(line)
    if (!inside && lower == target) { inside = 1; next }
    if (inside && substr(line, 1, 4) == "### ") { inside = 0 }
    if (inside) print line
  }
' <<<"$body_text" | sed '/./,$!d')

requested=()
while IFS= read -r token; do
  [[ -n "$token" ]] && requested+=("$token")
done < <(tr ',' '\n' <<<"$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

if [[ -n "${VERSIONS-}" ]]; then
  known=$(tr ',' '\n' <<<"$VERSIONS" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | awk 'NF && !seen[$0]++' | sort)
else
  known=$(gh api "repos/$REPO/contents/versions.json" -H "Accept: application/vnd.github.raw" \
    | jq -r '.versions[]?' | awk -F: 'NF >= 2 { print $2 }' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sort -u || true)
fi
valid_list=$(tr '\n' ',' <<<"$known" | sed 's/,$//; s/,/, /g')

reject() {
  local problem="$1"
  post_comment "$(printf '**This issue was closed by the version check.**\n\n**Reason:** %s\n\nSupported versions: %s\n\nEdit the **%s** field to only list versions the tree has a node for, then reopen the issue.' \
    "$problem" "$valid_list" "$FIELD")"
  if [[ -n "$LABEL_ON_OPEN" ]]; then
    gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --remove-label "$LABEL_ON_OPEN" > /dev/null 2>&1 || true
  fi
  gh issue close "$ISSUE_NUMBER" --repo "$REPO" --reason 'not planned' > /dev/null
  if [[ -n "$heading_found" ]]; then
    echo "#$ISSUE_NUMBER closed: $problem (parsed from **$FIELD** as \`$value\`)"
  else
    echo "#$ISSUE_NUMBER closed: $problem (field heading not found)"
  fi
  {
    echo "closed=true"
    echo "versions="
  } >> "$GITHUB_OUTPUT"
  exit 0
}

if [[ -z "$heading_found" ]]; then
  reject "Failed to find the **$FIELD** field (expected a \`### $FIELD\` heading)."
fi
if [[ -z "$value" ]]; then
  reject "The **$FIELD** field is empty."
fi
if (( ${#requested[@]} == 0 )); then
  reject "The **$FIELD** field is empty."
fi

mapfile -t requested < <(printf '%s\n' "${requested[@]}" | awk '!seen[$0]++')

no_test=$(tr ',' '\n' <<<"$NO_TEST_VERSIONS" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | awk 'NF')
no_test_example=$(head -1 <<<"$no_test")

bad=()
for token in "${requested[@]}"; do
  [[ "$token" =~ $VERSION_RE ]] && continue
  [[ "$token" == 'all' ]] && continue
  grep -qxF -- "$token" <<<"$no_test" || bad+=("$token")
done
if (( ${#bad[@]} > 0 )); then
  quoted=$(printf '`%s`, ' "${bad[@]}")
  reject "The **$FIELD** field (parsed as \`$value\`) is not a valid Minecraft version list: ${quoted%, }. Use comma-separated versions like \`1.19.2, 1.20.1\`, \`all\` for every version the tree has a node for, or \`${no_test_example}\` for a change that touches no Minecraft version."
fi

real=()
for version in "${requested[@]}"; do
  grep -qxF -- "$version" <<<"$no_test" || real+=("$version")
done
if (( ${#real[@]} > 0 )); then
  [[ -n "$known" ]] ||
    fail "$REPO has no versions.json node list and no versions input was given"

  expanded=()
  for version in "${real[@]}"; do
    if [[ "$version" == 'all' ]]; then
      while IFS= read -r each; do
        [[ -n "$each" ]] && expanded+=("$each")
      done <<<"$known"
    else
      expanded+=("$version")
    fi
  done
  mapfile -t real < <(printf '%s\n' "${expanded[@]}" | awk 'NF && !seen[$0]++')

  unknown=()
  for version in "${real[@]}"; do
    grep -qxF -- "$version" <<<"$known" || unknown+=("$version")
  done
  if (( ${#unknown[@]} > 0 )); then
    quoted=$(printf '`%s`, ' "${unknown[@]}")
    reject "The **$FIELD** field (parsed as \`$value\`) names versions with no node: ${quoted%, }. Add the version to the tree first, or list only supported versions."
  fi
fi

for version in "${real[@]}"; do
  gh label create "versions/$version" --repo "$REPO" --color 1D76DB \
    --description "Affects Minecraft $version" --force > /dev/null
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --add-label "versions/$version" > /dev/null
done

labelled_values=()
for token in "${requested[@]}"; do
  if [[ "$token" == 'all' ]]; then
    while IFS= read -r each; do
      [[ -n "$each" ]] && labelled_values+=("$each")
    done <<<"$known"
  else
    labelled_values+=("$token")
  fi
done
labelled=$(printf '%s\n' "${labelled_values[@]}" | awk 'NF && !seen[$0]++' | paste -sd' ' -)
echo "#$ISSUE_NUMBER affects $labelled"
{
  echo "versions=$labelled"
  echo "closed=$closed"
} >> "$GITHUB_OUTPUT"
