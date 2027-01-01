#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
name=$(basename "$root")
source "$root/scripts/template-set.sh"

registry="$root/consumers.json"
expected="$here/template-sets.csv"
update=0
[[ "${1:-}" == --update ]] && update=1

failed=0

table=''
if [[ -f "$root/templates.jsonl" ]]; then
  if ! table=$(jq -c -s 'map({key: .path, value: .types}) | from_entries' "$root/templates.jsonl"); then
    echo "::error::$name/templates.jsonl is not a list of {path, types} objects"
    exit 1
  fi
fi
table=${table:-{\}}

computed=$(mktemp)
trap 'rm -f "$computed"' EXIT
: > "$computed"

metadata_url() {
  printf 'https://raw.githubusercontent.com/%s/HEAD/.github/metadata.json' "$1"
}

if ! repos=$(jq -r 'if type == "array" and all(type == "string") then .[] else error("expected a JSON array of repo strings") end' "$registry"); then
  echo "::error::$name/consumers.json is not a JSON array of repo strings"
  exit 1
fi

while IFS= read -r repo; do
  [[ -n "$repo" ]] || continue
  templates="$root/templates"
  if [[ ! -d $templates ]]; then
    echo "::error::$name has no templates directory"
    failed=1
    continue
  fi
  if ! metadata=$(curl -fsSL --max-time 30 "$(metadata_url "$repo")" 2>/dev/null); then
    echo "::error::$repo: could not read .github/metadata.json; consumers declare their types there"
    failed=1
    continue
  fi
  if ! types=$(jq -c '.types // [] | if type == "array" then . else error("types must be an array") end' <<<"$metadata"); then
    echo "::error::$repo: .github/metadata.json has no valid types array"
    failed=1
    continue
  fi

  if ! selection=$(template_selection "$table" "$templates" "$types"); then
    echo "::error::$repo: selecting templates failed"
    failed=1
    continue
  fi
  set=$(awk -F'\t' '$1 == "keep" {print $2}' <<<"$selection" | LC_ALL=C sort)
  [[ -n "$set" ]] || set='(none)'
  { printf '%s' "$repo"; printf ',%s' $set; printf '\n'; } >> "$computed"
done <<<"$repos"

LC_ALL=C sort -o "$computed" "$computed"

if (( update )); then
  cp "$computed" "$expected"
  echo "wrote $expected"
  exit 0
fi

if [[ ! -f "$expected" ]]; then
  echo "::error::$expected is missing; run: bash $name/tests/template-sets.sh --update"
  exit 1
fi

if ! diff -u --label "recorded in $name/tests/template-sets.csv" --label "installed now" \
  <(LC_ALL=C sort "$expected") <(cat "$computed"); then
  echo "::error::a consumer's installed templates changed. If that is intended, run" \
    "'bash $name/tests/template-sets.sh --update' and commit the result with the change that caused it."
  failed=1
fi

if (( failed )); then
  exit 1
fi
echo "template sets match ($(wc -l < "$expected") consumers)"
