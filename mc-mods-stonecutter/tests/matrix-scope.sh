#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/../.github/workflows/type-node-matrix.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

plan=$work/plan.sh
awk '
  /name: Read the node list$/ { step = 1 }
  step && /^ *run: \|$/ { grab = 1; match($0, /^ */); indent = RLENGTH; next }
  grab {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^ */)
    if (RLENGTH <= indent) { exit }
    print substr($0, indent + 1)
  }
' "$workflow" > "$plan"

if [[ ! -s "$plan" ]]; then
  echo "could not extract the plan step from $workflow" >&2
  exit 1
fi

cat > "$work/versions.json" <<'JSON'
{
  "versions": [
    "1.19.2-fabric:minecraft:client",
    "1.19.2-forge:minecraft:client",
    "1.20.1-fabric:minecraft:client",
    "1.21.4-fabric:minecraft:client"
  ]
}
JSON

fail=0
check() {
  local name=$1 selected=$2 want_status=$3 want=$4
  local out status output
  output=$work/out-$name
  : > "$output"
  out=$(cd "$work" && SELECTED="$selected" SKIP_VERSIONS="docs,metadata" GITHUB_OUTPUT="$output" \
    bash "$plan" 2> "$work/err-$name")
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/err-$name" >&2
    fail=1
    return
  fi
  if [[ "$want_status" == "0" ]]; then
    out=$(grep '^nodes=' "$output" | tail -1 | sed 's/^nodes=//' | jq -r 'join(" ")')
  else
    out=""
  fi
  if [[ "$out" != "$want" ]]; then
    echo "FAIL $name: got '$out', wanted '$want'" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

check "no selection" "" 0 "1.19.2-fabric 1.19.2-forge 1.20.1-fabric 1.21.4-fabric"
check "one version" "1.19.2" 0 "1.19.2-fabric 1.19.2-forge"
check "two versions" "1.20.1,1.19.2" 0 "1.19.2-fabric 1.19.2-forge 1.20.1-fabric"
check "spaces" " 1.20.1 , 1.21.4 " 0 "1.20.1-fabric 1.21.4-fabric"
check "unknown version" "1.99" 1 ""
check "docs only" "docs" 0 ""
check "metadata only" "metadata" 0 ""
check "docs beside a version" "docs,1.19.2" 0 "1.19.2-fabric 1.19.2-forge"

if (( fail )); then
  exit 1
fi
echo "plan narrows the tree to the selected versions' nodes"
