#!/usr/bin/env bash
# Validates the issue form's affected-version field and applies the versions/<mc> labels.
#
# The supported set is read from the repository's own `versions.json` - every node's Minecraft version
# in the single tree - so a shared action can never drift from the versions a consumer actually
# carries. `versions` overrides that when a caller wants the list pinned in a workflow instead.
#
# A value in `NO_TEST_VERSIONS` (`docs`, `metadata`) is not a Minecraft version but a scope: it is the
# answer for a change that touches no version at all, so it needs no branch, gets no `versions/<mc>`
# label, and satisfies the field on its own.
#
# `all` is the opposite scope: every version the tree has a node for. It is accepted as a word of its
# own and expanded before the node check, so the issue ends up labelled exactly as if it had listed
# the tree's versions, and the pull request's scope step (`all` there means "the whole tree") agrees
# with the label set. A tree with no nodes has nothing to expand, which stays an error.
#
# An issue naming a line that does not exist cannot be worked, so it is commented, closed and
# tagged addressed in the same step. That closure is deliberate, not a failure: the job exits 0.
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

# The tag means "nothing has happened to this issue yet", so it goes on at open and comes off in the
# same step as any comment CI leaves - including the rejection below.
if [[ -n "$LABEL_ON_OPEN" && "${EVENT_ACTION-}" == 'opened' ]]; then
  gh label create "$LABEL_ON_OPEN" --repo "$REPO" --color fbca04 \
    --description 'Nothing has happened to this issue yet' --force > /dev/null
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --add-label "$LABEL_ON_OPEN" > /dev/null
fi

# Upserted by marker: an issue edited twice must not collect a comment per attempt.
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

# Read the field once, so every message below names the same heading the form uses.
body_text=$(jq -r '.body // ""' <<<"$issue")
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
' <<<"$body_text")

requested=()
while IFS= read -r token; do
  [[ -n "$token" ]] && requested+=("$token")
done < <(tr ',' '\n' <<<"$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

if [[ -n "${VERSIONS-}" ]]; then
  known=$(tr ',' '\n' <<<"$VERSIONS" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | awk 'NF && !seen[$0]++' | sort)
else
  # A single-tree consumer lists its nodes in `versions.json` as `name:minecraft:build script`; the
  # Minecraft version is the middle field, and it is the only set the tree can claim to carry.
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
  echo "#$ISSUE_NUMBER closed: $problem"
  {
    echo "closed=true"
    echo "versions="
  } >> "$GITHUB_OUTPUT"
  exit 0
}

if [[ -z "$value" ]]; then
  reject "The issue has no **$FIELD** field."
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
  reject "Not a valid Minecraft version list: ${quoted%, }. Use comma-separated versions like \`1.19.2, 1.20.1\`, \`all\` for every version the tree has a node for, or \`${no_test_example}\` for a change that touches no Minecraft version."
fi

# Only a real version has to have a branch. A field naming nothing but no-test values is complete on
# its own, which is the whole point of them: the change has no version to port.
real=()
for version in "${requested[@]}"; do
  grep -qxF -- "$version" <<<"$no_test" || real+=("$version")
done
if (( ${#real[@]} > 0 )); then
  [[ -n "$known" ]] ||
    fail "$REPO has no versions.json node list and no versions input was given"

  # `all` is every version with a node, expanded here so the issue is labelled exactly as if it had
  # listed them, and so a mixed `all, 1.19.2` dedupes rather than labelling that version twice.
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
    reject "No node in \`versions.json\` exists for: ${quoted%, }. Add the version to the tree first, or list only supported versions."
  fi
fi

for version in "${real[@]}"; do
  gh label create "versions/$version" --repo "$REPO" --color 1D76DB \
    --description "Affects Minecraft $version" --force > /dev/null
  gh issue edit "$ISSUE_NUMBER" --repo "$REPO" --add-label "versions/$version" > /dev/null
done

# The output names the versions that were actually labelled, so `all` reads back as the tree's
# versions rather than as the word, which is what a caller comparing against `versions/<mc>` expects.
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
