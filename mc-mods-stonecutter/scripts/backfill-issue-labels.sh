#!/usr/bin/env bash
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

[[ -n "$repo_dir" ]] && git -C "$repo_dir" rev-parse -q --verify HEAD >/dev/null \
  || { echo "::error::--repo-dir must be a git checkout"; exit 1; }
if [[ -z "$tag" ]]; then
  tag=$(git -C "$repo_dir" tag --list 'v*' --sort=-v:refname | head -1)
fi
[[ -n "$tag" ]] || { echo "::error::$repo_dir has no release tag to compare against"; exit 1; }
git -C "$repo_dir" rev-parse -q --verify "refs/tags/$tag" >/dev/null \
  || { echo "::error::$repo_dir has no tag $tag"; exit 1; }

echo "$REPO: comparing against $tag ($(git -C "$repo_dir" rev-parse --short "$tag"))"

if ! fixes=$(
  git -C "$repo_dir" log --format='%H%x1f%B%x1e' origin/development | awk '
    BEGIN { RS = "\036"; FS = "\037" }
    {
      gsub(/^\n+/, "")
      gsub(/\n+$/, "")
      if ($0 == "") next
      sha = $1
      body = $0
      sub(/^[^\037]*\037/, "", body)
      n = split(body, lines, "\n")
      for (i = 1; i <= n; i++) {
        if (match(lines[i], /^(Fixes|Closes|Resolves) #[0-9]+$/)) {
          number = substr(lines[i], index(lines[i], "#") + 1)
          if (!(number in seen)) {
            seen[number] = sha
            order[++count] = number
          }
        }
      }
    }
    END { for (i = 1; i <= count; i++) print order[i] "\t" seen[order[i]] }
  ' | sort -n
); then
  echo "::error::could not read the commits on development"
  exit 1
fi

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
      >/dev/null || { echo "::error::could not create the $name label"; exit 1; }
  done
fi

edit() {
  local number="$1"
  shift
  if (( dry_run )); then
    echo "  would: gh issue edit $number $*"
    return 0
  fi
  if ! gh issue edit "$number" --repo "$REPO" "$@" >/dev/null; then
    echo "::error::$REPO#$number: could not apply $*"
    return 1
  fi
}

drop_label() {
  (( dry_run )) && { echo "  would: gh issue edit $1 --remove-label $2"; return 0; }
  gh issue edit "$1" --repo "$REPO" --remove-label "$2" >/dev/null 2>&1 || true
}

left_alone=0
fixed=0
required=0
while IFS=$'\t' read -r number state reason; do
  [[ -n "$number" ]] || continue
  state=$(tr '[:upper:]' '[:lower:]' <<<"$state")
  reason=$(tr '[:lower:]' '[:upper:]' <<<"$reason")

  if [[ "$state" == 'closed' && "$reason" == 'NOT_PLANNED' ]]; then
    left_alone=$(( left_alone + 1 ))
    continue
  fi

  sha=$(awk -v n="$number" -F'\t' '$1 == n { print $2; exit }' <<<"$fixes")

  if [[ -n "$sha" ]] && is_shipped "$sha"; then
    echo "#$number ($state): shipped in $tag by ${sha:0:7}"
    edit "$number" --add-label resolved || exit 1
    drop_label "$number" fixed-in-dev
    drop_label "$number" unaddressed
    if [[ "$state" == 'open' ]]; then
      if (( dry_run )); then
        echo "  would: gh issue close $number --reason completed"
      else
        gh issue close "$number" --repo "$REPO" --reason completed >/dev/null || exit 1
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
        gh issue reopen "$number" --repo "$REPO" >/dev/null || exit 1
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
