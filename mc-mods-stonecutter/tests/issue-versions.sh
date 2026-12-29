#!/usr/bin/env bash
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
  *" -X "*)
    log "$*"
    echo '{}'
    exit 0
    ;;
  *"/comments"*) exit 0 ;;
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

issue_body() {
  printf '### Kind\n\nBug\n\n### Affected Minecraft versions\n\n%s\n\n### Description\n\nlogs\n' "$1"
}

fail=0
run() {
  local name=$1 field=$2 versions=$3 no_test=$4 want_status=$5 want_line=$6 want_log=$7
  local want_absent=${8-} want_comment=${9-} raw_body=${10-}
  local out=$work/out-$name logfile=$work/log-$name status
  : > "$out"
  : > "$logfile"
  if [[ -n "$raw_body" ]]; then
    jq -n --arg body "$raw_body" '{state: "open", body: $body}' > "$work/issue.json"
  else
    jq -n --arg body "$(issue_body "$field")" '{state: "open", body: $body}' > "$work/issue.json"
  fi

  local envs=(
    PATH="$work/bin:$PATH" REPO=acme/widget ISSUE_NUMBER=7
    FAKE_LOG="$logfile" FAKE_ISSUE="$work/issue.json" FAKE_VERSIONS="$versions"
    GITHUB_OUTPUT="$out"
  )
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
  if [[ -n "$want_comment" ]] && ! grep -qF -- "$want_comment" "$logfile"; then
    echo "FAIL $name: wanted '$want_comment' in the close comment:" >&2
    sed 's/^/  /' "$logfile" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

TREE='{"versions":["1.19.2-forge:1.19.2:versions/1.19.2-forge/build.gradle.kts","1.19.2-fabric:1.19.2:versions/1.19.2-fabric/build.gradle.kts"]}'
TREE_TWO='{"versions":["1.19.2-forge:1.19.2:versions/1.19.2-forge/build.gradle.kts","1.20.1-fabric:1.20.1:versions/1.20.1-fabric/build.gradle.kts"]}'
NO_NODES='{"versions":[]}'
run "docs only, no nodes" "docs" "$NO_NODES" "" 0 "versions=docs" "" "issue close"
run "metadata only" "metadata" "$NO_NODES" "" 0 "versions=metadata" "" "issue close"
run "docs beside a version" "docs, 1.19.2" "$TREE" "" 0 "versions=docs 1.19.2" \
  "versions/1.19.2" "versions/docs"
run "unknown version" "1.99" "$TREE" "" 0 "closed=true" "issue close" "" \
  'parsed as `1.99`) names versions with no node: `1.99`'
run "not a version" "foo" "$TREE" "" 0 "closed=true" "issue close" "" \
  'parsed as `foo`) is not a valid Minecraft version list: `foo`'
run "missing heading" "all" "$TREE_TWO" "" 0 "closed=true" "issue close" "" \
  'Failed to find the **Affected Minecraft versions** field (expected a `### Affected Minecraft versions` heading)' \
  $'### Kind\n\nBug\n\n## Affected Minecraft versions\n\nall\n'
run "empty field" "" "$TREE_TWO" "" 0 "closed=true" "issue close" "" \
  'The **Affected Minecraft versions** field is empty' \
  $'### Kind\n\nBug\n\n### Affected Minecraft versions\n\n### Description\n\nlogs\n'
run "valid all keeps raw field" "all" "$TREE_TWO" "" 0 "versions=1.19.2 1.20.1" "" "issue close"
run "all expands to the tree" "all" "$TREE_TWO" "" 0 "versions=1.19.2 1.20.1" "versions/1.20.1" "issue close"
run "all beside a version" "all, 1.20.1" "$TREE_TWO" "" 0 "versions=1.19.2 1.20.1" "versions/1.19.2" "issue close"
run "all with no nodes" "all" "$NO_NODES" "" 1 "" "" "issue close"
run "opted out" "docs" "$NO_NODES" __empty__ 0 "closed=true" "issue close"

if (( fail )); then
  exit 1
fi
echo "the affected-version field accepts docs beside real versions, and all as the whole tree"
