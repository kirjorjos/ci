#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
script=${RULESETS_SCRIPT:-$root/scripts/rulesets.sh}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

write_tree() {
  local dir=$1 suite=$2
  mkdir -p "$dir"

  cat > "$dir/minecheck-ci.yml" <<'YAML'
name: Shared CI
on:
  pull_request:
jobs:
  dispatch:
    uses: ./.github/workflows/dispatch.yml
YAML

  cat > "$dir/dispatch.yml" <<'YAML'
on:
  workflow_call:
jobs:
  resolve:
    name: Resolve check types
    runs-on: ubuntu-latest
    steps:
      - run: "true"
  lifecycle:
    name: Lifecycle
    uses: ./.github/workflows/type-lifecycle.yml
  rules:
    name: Rules
    uses: ./.github/workflows/type-rules.yml
YAML

  cat > "$dir/type-lifecycle.yml" <<'YAML'
on:
  workflow_call:
jobs:
  loaders:
    name: Read the loaders
    runs-on: ubuntu-latest
    steps:
      - run: "true"
  suites:
    name: __SUITE__
    runs-on: ubuntu-latest
    strategy:
      matrix:
        loader: [fabric, forge]
    steps:
      - run: "true"
YAML
  sed -i "s|__SUITE__|$suite|" "$dir/type-lifecycle.yml"

  cat > "$dir/type-rules.yml" <<'YAML'
on:
  workflow_call:
jobs:
  rules:
    name: Validate PR rules
    runs-on: ubuntu-latest
    steps:
      - run: "true"
YAML
}

write_rulesets() {
  local file=$1 context=$2
  jq -n --arg context "$context" '[
    {
      "name": "Version development",
      "target": "branch",
      "enforcement": "active",
      "conditions": {"ref_name": {"include": ["refs/heads/*/development"], "exclude": []}},
      "rules": [
        {
          "type": "required_status_checks",
          "parameters": {
            "strict_required_status_checks_policy": true,
            "required_status_checks": [{"context": $context}]
          }
        }
      ]
    }
  ]' > "$file"
}

write_tree "$work/matrix/.github/workflows" '${{ matrix.loader }}'
write_rulesets "$work/reportable.json" "dispatch / Lifecycle / forge"
jq '. + [{
  "name": "second",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": []}},
  "rules": [{
    "type": "required_status_checks",
    "parameters": {"required_status_checks": [{"context": "dispatch / Rules / Validate PR rules"}]}
  }]
}]' "$work/reportable.json" > "$work/reportable.tmp"
mv "$work/reportable.tmp" "$work/reportable.json"

write_tree "$work/plain/.github/workflows" "loader suite"
write_rulesets "$work/absent.json" "dispatch / Forge / Build"

fail=0
run() {
  GH_TOKEN=stub bash "$script" --repo acme/widget --workflows "$1" --rulesets "$2" 2>&1
}

if ! out=$(run "$work/matrix/.github/workflows" "$work/reportable.json"); then
  printf '%s\n' "$out" | sed 's/^/  /'
  echo "::error::a name ending in a matrix expression no longer matches its expanded context"
  fail=1
elif [[ $out != *"every required context has a provider"* ]]; then
  printf '%s\n' "$out" | sed 's/^/  /'
  echo "::error::the offline run passed without reporting that every context has a provider"
  fail=1
fi

if out=$(run "$work/plain/.github/workflows" "$work/absent.json"); then
  echo "::error::a context no job reports passed, so the matcher accepts anything"
  fail=1
elif [[ $out != *'requires `dispatch / Forge / Build`, which no job reports'* ]]; then
  printf '%s\n' "$out" | sed 's/^/  /'
  echo "::error::the unprovided context failed without naming itself"
  fail=1
fi

(( fail == 0 )) || exit 1
echo "ruleset matcher ok: matrix suffix matches, absent context still fails"
