#!/usr/bin/env bash
# Pins which nodes the tree's matrix runs: a pull request passes the Minecraft versions its issue
# names, and `plan` narrows the tree to those versions' nodes. Empty means every node, which is what
# a promotion gets. A scope naming only `docs`/`metadata` means no node at all.
#
# This is the other half of pr-scope.sh. That one decides the versions; this one decides the nodes,
# and a bug here is either a matrix that tests nothing (a version with no node silently dropped) or
# an error that reads like a pass.
#
#   bash mc-mods-stonecutter/tests/matrix-scope.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/../.github/workflows/type-node-matrix.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The plan step's Python, dedented. The step is a `run: |` block, so every line loses the indentation
# of the `python3 - <<'PY'` line it was extracted under.
plan=$work/plan.py
awk '
  /name: Read the node list$/ { step = 1 }
  step && /python3 - <<.PY.$/ {
    grab = 1
    match($0, /^ */)
    indent = RLENGTH
    next
  }
  grab {
    if ($0 ~ /^ *PY$/) { exit }
    print substr($0, indent + 1)
  }
' "$workflow" > "$plan"

if [[ ! -s "$plan" ]]; then
  echo "could not extract the plan step's Python from $workflow" >&2
  exit 1
fi

# A tree's own node list, small enough to read.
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
  local out status
  out=$(cd "$work" && SELECTED="$selected" SKIP_VERSIONS="docs,metadata" python3 "$plan" 2> "$work/err-$name")
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/err-$name" >&2
    fail=1
    return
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
# A scope for a change that touches no node: `docs`/`metadata` select nothing, and that is the
# answer rather than an unknown version.
check "docs only" "docs" 0 ""
check "metadata only" "metadata" 0 ""
check "docs beside a version" "docs,1.19.2" 0 "1.19.2-fabric 1.19.2-forge"

if (( fail )); then
  exit 1
fi
echo "plan narrows the tree to the selected versions' nodes"
