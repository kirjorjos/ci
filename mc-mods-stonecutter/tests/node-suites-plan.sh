#!/usr/bin/env bash
# Pins the two probes a suite sweep makes: which nodes the plan puts in the matrix for a suite, and
# which tasks a leg then runs.
#
# Both read the same two scripts trees - `tests/scripts`, which every node runs, and
# `versions/tests/<mc>/scripts`, which overrides a file for one Minecraft version - so a suite whose
# script lives in the shared tree keeps every node, and one that is overlaid keeps its own version's.
# A drift between the two probes is the failure this exists for: the plan counts a node in and the
# leg exits saying it has no such suite, which is a matrix leg that fails after the whole configure.
#
#   bash mc-mods-stonecutter/tests/node-suites-plan.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/node-suites.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# extract <step name> <output file> - one step's `run: |` block, dedented. A `run: |` body is
# indented under its own `run:`, so the first line shallower than that ends the block.
extract() {
  local name=$1 out=$2
  awk -v want="name: $name" '
    index($0, want) { step = 1 }
    step && /^        run: \|$/ { grab = 1; next }
    grab {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^ */)
      if (RLENGTH < 10) { exit }
      print substr($0, 11)
    }
  ' "$workflow" > "$out"
  if [[ ! -s "$out" ]]; then
    echo "could not extract the '$name' step from $workflow" >&2
    exit 1
  fi
}

plan=$work/plan.sh
suites=$work/suites.sh
extract "Read the node list" "$plan"
extract "Run the suites" "$suites"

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

# The leg's only outward effect is the Gradle invocation, so a stub that echoes its arguments is the
# whole run.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' > "$work/gradlew"
chmod +x "$work/gradlew"

fail=0

# reset_tree - no shared scripts and no overlays; every case starts from nothing.
reset_tree() {
  rm -rf "$work/tests" "$work/versions"
}
shared() { mkdir -p "$work/tests/scripts"; : > "$work/tests/scripts/$1"; }
overlay() { mkdir -p "$work/versions/tests/$1/scripts"; : > "$work/versions/tests/$1/scripts/$2"; }

check_plan() {
  local name=$1 nodes=$2 suites_sel=$3 want_status=$4 want=$5
  local out status got=""
  out=$(cd "$work" && GITHUB_OUTPUT="$work/out-$name" NODES="$nodes" SUITES="$suites_sel" \
    bash "$plan" 2> "$work/err-$name")
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/err-$name" >&2
    fail=1
    return
  fi
  if [[ -f "$work/out-$name" ]]; then
    got=$(sed -n 's/^nodes=//p' "$work/out-$name" | jq -r 'join(" ")')
  fi
  if [[ "$got" != "$want" ]]; then
    echo "FAIL $name: got '$got', wanted '$want'" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

check_tasks() {
  local name=$1 node=$2 suites_sel=$3 want_status=$4 want=$5
  local out status got
  out=$(cd "$work" && NODE="$node" SUITES="$suites_sel" bash "$suites" 2> "$work/err-$name")
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/err-$name" >&2
    fail=1
    return
  fi
  got=$(printf '%s\n' "$out" | sed -n 's/^\(test-[^ ]*\)$/\1/p' | tr '\n' ' ' | sed 's/ *$//')
  if [[ "$got" != "$want" ]]; then
    echo "FAIL $name: got '$got', wanted '$want'" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

# ---- the plan: which nodes run a suite --------------------------------------------------------

reset_tree
shared checkpoint-client.lua
check_plan "shared script reaches every node" all checkpoint 0 \
  "1.19.2-fabric 1.19.2-forge 1.20.1-fabric 1.21.4-fabric"

reset_tree
overlay 1.19.2 checkpoint-client.lua
check_plan "an overlay reaches its own version only" all checkpoint 0 \
  "1.19.2-fabric 1.19.2-forge"

reset_tree
shared checkpoint-client.lua
overlay 1.20.1 checkpoint-client.lua
check_plan "an overlay does not hide the shared tree" all checkpoint 0 \
  "1.19.2-fabric 1.19.2-forge 1.20.1-fabric 1.21.4-fabric"

reset_tree
check_plan "no script leaves the suite with no node" all checkpoint 1 ""

reset_tree
check_plan "all takes every node" all all 0 \
  "1.19.2-fabric 1.19.2-forge 1.20.1-fabric 1.21.4-fabric"

reset_tree
check_plan "an unknown suite is an error" all lifecycle 1 ""

# ---- the leg: which tasks those nodes then run ------------------------------------------------

reset_tree
shared checkpoint-client.lua
shared checkpoint-server-client.lua
shared checkpoint-fail-client.lua
check_tasks "every shared script is a task" 1.21.4-fabric checkpoint 0 \
  "test-1.21.4-fabric-checkpoint test-1.21.4-fabric-checkpoint-server test-1.21.4-fabric-checkpoint-fail"

reset_tree
overlay 1.19.2 checkpoint-client.lua
overlay 1.19.2 checkpoint-server-client.lua
overlay 1.19.2 checkpoint-fail-client.lua
check_tasks "a version's overlay is that node's tasks" 1.19.2-forge checkpoint 0 \
  "test-1.19.2-forge-checkpoint test-1.19.2-forge-checkpoint-server test-1.19.2-forge-checkpoint-fail"

reset_tree
shared checkpoint-client.lua
overlay 1.19.2 checkpoint-server-client.lua
overlay 1.19.2 checkpoint-fail-client.lua
check_tasks "overlay and shared combine on that version" 1.19.2-fabric checkpoint 0 \
  "test-1.19.2-fabric-checkpoint test-1.19.2-fabric-checkpoint-server test-1.19.2-fabric-checkpoint-fail"
check_tasks "another version sees only the shared tree" 1.20.1-fabric checkpoint 0 \
  "test-1.20.1-fabric-checkpoint"

reset_tree
check_tasks "no script is an error, not an empty run" 1.20.1-fabric checkpoint 1 ""

reset_tree
check_tasks "all is one task" 1.19.2-forge all 0 "test-1.19.2-forge"

if (( fail )); then
  exit 1
fi
echo "the suite sweep reads the shared scripts and the per-version overlay in both probes"
