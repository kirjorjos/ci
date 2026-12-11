#!/usr/bin/env bash
# Pins what the issue form's affected-version field may say: a real version has to have a node in the
# tree's `versions.json`, and a no-test value (`docs`, `metadata`) is a scope that needs none -
# which is what lets a documentation change be worked without inventing a Minecraft version for it.
#
# The check closes the issues it rejects, so a wrong answer here is an issue someone has to reopen. The
# stub `gh` records every write, so the assertions can say exactly what was done.
#
#   bash <product>/tests/issue-versions.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
product=$(dirname "$here")
check_script=$product/types/issues/version-check/version-check.sh
[[ -f "$check_script" ]] || {
  echo "no version check at $check_script" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
# Only the calls the version check makes. Every write is appended to $FAKE_LOG.
set -uo pipefail
log() { printf '%s\n' "$*" >> "${FAKE_LOG:-/dev/null}"; }
case "${1-}" in
  label | issue)
    log "$*"
    exit 0
    ;;
  api) ;;
  *)
    echo "fake gh: unsupported command: $*" >&2
    exit 1
    ;;
esac
shift
joined=" $* "
case "$joined" in
  *"/comments"*) exit 0 ;;
  *" -X "*)
    log "$*"
    echo '{}'
    exit 0
    ;;
  *"/contents/versions.json"*)
    printf '%s\n' "${FAKE_VERSIONS-{\"versions\":[]}}"
    exit 0
    ;;
  *"/issues/"*)
    cat "$FAKE_ISSUE"
    exit 0
    ;;
esac
echo '{}'
GH
chmod +x "$work/bin/gh"

# The issue form's rendering: one `### <question>` section per field, the answer under it.
issue_body() {
  printf '### Kind\n\nBug\n\n### Affected Minecraft versions\n\n%s\n\n### Description\n\nlogs\n' "$1"
}

fail=0
# run <name> <field> <versions.json body> <no-test values or unset> <want status> <want output line> <want log> <want log absent>
run() {
  local name=$1 field=$2 versions=$3 no_test=$4 want_status=$5 want_line=$6 want_log=$7
  local want_absent=${8-}
  local out=$work/out-$name logfile=$work/log-$name status
  : > "$out"
  : > "$logfile"
  jq -n --arg body "$(issue_body "$field")" '{state: "open", body: $body}' > "$work/issue.json"

  local envs=(
    PATH="$work/bin:$PATH" REPO=acme/widget ISSUE_NUMBER=7
    FAKE_LOG="$logfile" FAKE_ISSUE="$work/issue.json" FAKE_VERSIONS="$versions"
    GITHUB_OUTPUT="$out"
  )
  # An empty argument means "unset", so the action's own default applies; `__empty__` is the explicit
  # opt-out a product with no no-test scope would pass.
  case "$no_test" in
    '') ;;
    __empty__) envs+=(NO_TEST_VERSIONS=) ;;
    *) envs+=(NO_TEST_VERSIONS="$no_test") ;;
  esac
  env "${envs[@]}" bash "$check_script" > "$work/log-$name.txt" 2>&1
  status=$?

  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/log-$name.txt" >&2
    fail=1
    return
  fi
  if [[ -n "$want_line" ]] && ! grep -qx "$want_line" "$out"; then
    echo "FAIL $name: wanted '$want_line' in the outputs:" >&2
    sed 's/^/  /' "$out" >&2
    fail=1
    return
  fi
  if [[ -n "$want_log" ]] && ! grep -qF -- "$want_log" "$logfile"; then
    echo "FAIL $name: wanted '$want_log' among the writes:" >&2
    sed 's/^/  /' "$logfile" >&2
    fail=1
    return
  fi
  if [[ -n "$want_absent" ]] && grep -qF -- "$want_absent" "$logfile"; then
    echo "FAIL $name: did not want '$want_absent' among the writes:" >&2
    sed 's/^/  /' "$logfile" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

# The tree's node list is `versions.json`: a version it has no node for is rejected, and one it lists
# is labelled without asking for a branch that does not exist.
TREE='{"versions":["1.19.2-forge:1.19.2:versions/1.19.2-forge/build.gradle.kts","1.19.2-fabric:1.19.2:versions/1.19.2-fabric/build.gradle.kts"]}'
# Two Minecraft lines, so `all` is visibly an expansion rather than a synonym for the one version.
TREE_TWO='{"versions":["1.19.2-forge:1.19.2:versions/1.19.2-forge/build.gradle.kts","1.20.1-fabric:1.20.1:versions/1.20.1-fabric/build.gradle.kts"]}'
NO_NODES='{"versions":[]}'
# A `docs` issue is complete on its own, and must not be closed for naming no version.
run "docs only, no nodes" "docs" "$NO_NODES" "" 0 "versions=docs" "" "issue close"
run "metadata only" "metadata" "$NO_NODES" "" 0 "versions=metadata" "" "issue close"
# Beside a real version it is just another scope value: the version still needs its node and its label,
# and the no-test value gets neither.
run "docs beside a version" "docs, 1.19.2" "$TREE" "" 0 "versions=docs 1.19.2" \
  "versions/1.19.2" "versions/docs"
# The existing verdicts stay: a version with no node and a value that is not a version are rejected.
run "unknown version" "1.99" "$TREE" "" 0 "closed=true" "issue close" ""
run "not a version" "foo" "$TREE" "" 0 "closed=true" "issue close" ""
# `all` is every version with a node: the issue is labelled exactly as if it had listed the tree's
# versions, and mixed with one of them it labels that version once rather than twice.
run "all expands to the tree" "all" "$TREE_TWO" "" 0 "versions=1.19.2 1.20.1" "versions/1.20.1" "issue close"
run "all beside a version" "all, 1.20.1" "$TREE_TWO" "" 0 "versions=1.19.2 1.20.1" "versions/1.19.2" "issue close"
# A tree with no nodes has nothing to expand, so `all` fails the job the way a real version with no
# node list does, instead of closing the issue.
run "all with no nodes" "all" "$NO_NODES" "" 1 "" "" "issue close"
# Opting out restores the strict answer, which is what a product with no no-test scope wants.
run "opted out" "docs" "$NO_NODES" __empty__ 0 "closed=true" "issue close"

if (( fail )); then
  exit 1
fi
echo "the affected-version field accepts docs beside real versions, and all as the whole tree"
