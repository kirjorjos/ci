#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
name=$(basename "$root")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

product=$work/product
state=$work/state
mkdir -p "$product/templates" "$state/branches/development" "$state/branches/main"

printf 'shared doc\n' >"$product/templates/a.md"
printf 'alpha template\n' >"$product/templates/type1.yml"
printf 'beta template\n' >"$product/templates/type2.yml"
printf 'retired\n' >"$product/templates/old.yml"
cat >"$product/templates.jsonl" <<'JSONL'
{"path":"type1.yml","types":["alpha"]}
{"path":"type2.yml","types":["beta"]}
{"path":"old.yml","types":[]}
JSONL
printf '%s\n' '{"name":"ci","color":"ededed","description":"shared"}' >"$product/labels.jsonl"

printf '%s\n' '["acme/widget"]' >"$product/consumers.json"

mkdir -p "$state/branches/development/.github" "$state/branches/main/.github"
printf '{"types":["alpha"]}\n' >"$state/branches/development/.github/metadata.json"
printf '{"types":["alpha"]}\n' >"$state/branches/main/.github/metadata.json"
printf 'shared doc\n' >"$state/branches/development/a.md"
printf 'stale\n' >"$state/branches/development/old.yml"
printf 'development\nmain\n' >"$state/branch-names"
: >"$state/log.jsonl"

out=$(cd "$work" && env \
  GH_TOKEN=stub \
  SOURCE_SHA=test-sha \
  PATH="$here/fake-gh:$PATH" \
  FAKE_GH_DIR="$state" \
  FAKE_DEFAULT_BRANCH="development" \
  bash "$root/scripts/sync.sh" "$product" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::$name/scripts/sync.sh exited $status against the stub"
  exit 1
fi

log=$(cat "$state/log.jsonl")
problems=()

sha_of_file() {
  local file=$1
  printf '%s' "$(cat "$file")" | git hash-object --stdin
}
sha_of_text() {
  printf '%s' "$1" | git hash-object --stdin
}

blobs=$(jq -r 'select(.op == "blob") | .sha' <<<"$log" | sort)
shared_sha=$(sha_of_text 'shared doc
')
alpha_sha=$(sha_of_text 'alpha template
')
beta_sha=$(sha_of_text 'beta template
')
expected_blobs=$(printf '%s\n%s\n' "$shared_sha" "$alpha_sha" | sort)
if [[ $blobs != "$expected_blobs" ]]; then
  problems+=("blob shas $(tr '\n' ' ' <<<"$blobs") != $(tr '\n' ' ' <<<"$expected_blobs") (a beta-typed template becoming a blob means the selection is not honoured)")
fi
if grep -qF "$beta_sha" <<<"$blobs"; then
  problems+=("a template the consumer has no type for was uploaded")
fi

tree_count=$(jq -s '[.[] | select(.op == "tree")] | length' <<<"$log")
if (( tree_count != 2 )); then
  problems+=("$tree_count trees written, expected 2 (one per branch)")
else
  default_tree=$(jq -n -c --arg alpha "$alpha_sha" '[
    {path: "type1.yml", sha: $alpha}
  ] | sort_by(.path)')
  bare_tree=$(jq -n -c --arg shared "$shared_sha" --arg alpha "$alpha_sha" '[
    {path: "a.md", sha: $shared},
    {path: "type1.yml", sha: $alpha}
  ] | sort_by(.path)')
  found_default=0
  found_bare=0
  while IFS= read -r tree; do
    [[ -n $tree ]] || continue
    normalized=$(jq -c 'map({path: .path, sha: (.sha // null)}) | sort_by(.path)' <<<"$tree")
    [[ $normalized == "$default_tree" ]] && found_default=1
    [[ $normalized == "$bare_tree" ]] && found_bare=1
  done < <(jq -c 'select(.op == "tree") | .body.tree' <<<"$log")
  (( found_default )) || problems+=("no tree adds type1.yml == $default_tree")
  (( found_bare )) || problems+=("no tree adds a.md + type1.yml == $bare_tree")
fi

commit_count=$(jq -s '[.[] | select(.op == "commit")] | length' <<<"$log")
if (( commit_count != 2 )); then
  problems+=("$commit_count commits, expected 2")
fi
while IFS= read -r commit; do
  [[ -n $commit ]] || continue
  if [[ $(jq -r '.message' <<<"$commit") != "chore: sync shared CI (test-sha)" ]]; then
    problems+=("commit message $(jq -c '.message' <<<"$commit")")
  fi
  if (( $(jq '.parents | length' <<<"$commit") != 1 )); then
    problems+=("commit parents $(jq -c '.parents' <<<"$commit")")
  fi
  if [[ $(jq -r '.tree' <<<"$commit") != "tree-new" ]]; then
    problems+=("commit tree $(jq -r '.tree' <<<"$commit")")
  fi
done < <(jq -c 'select(.op == "commit") | .body' <<<"$log")

refs=$(jq -r 'select(.op == "ref") | .branch' <<<"$log" | sort)
if [[ $refs != $'development\nmain' ]]; then
  problems+=("branches moved: $(tr '\n' ' ' <<<"$refs")")
fi
ref_shas=$(jq -r 'select(.op == "ref") | .sha' <<<"$log" | sort -u)
if [[ $ref_shas != "commit-new" ]]; then
  problems+=("refs point at $(tr '\n' ' ' <<<"$ref_shas")")
fi

if (( ${#problems[@]} > 0 )); then
  for problem in "${problems[@]}"; do
    echo "::error::$problem"
  done
  exit 1
fi
echo "write loop ok: $(jq -s '[.[] | select(.op == "blob")] | length' <<<"$log") blobs, $tree_count trees, $commit_count commits"

for expected in \
  "skipping type2.yml (no beta type)" \
  "skipping old.yml (no type implies it)" \
  "Wrote 1 file(s) to acme/widget@development" \
  "Wrote 2 file(s) to acme/widget@main"
do
  if ! grep -qF -- "$expected" <<<"$out"; then
    echo "::error::missing from the sync's output: $expected"
    exit 1
  fi
done
