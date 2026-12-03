#!/usr/bin/env bash
# Pins the release job's wait on the promotion pull request: a promotion runs the whole tree through
# `pr-validation`, and the release merges it only once those checks are green. Without the wait the
# merge happened the moment the pull request existed, so the suite the promotion had just started
# could not have said anything about what was published.
#
# The step is extracted from release.yml rather than copied. `gh` is a stub: one call answers the
# check list and one records the merge.
#
#   bash mc-mods-stonecutter/tests/release-promotion.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

step=$work/merge.sh
awk '
  /^ *- name: Merge the promotion PRs$/ { found = 1 }
  found && !grab && /^ *run: \|$/ { grab = 1; next }
  grab {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^ */)
    if (bodyindent == "") { bodyindent = RLENGTH }
    if (RLENGTH < bodyindent) { exit }
    print substr($0, bodyindent + 1)
  }
' "$workflow" > "$step"

if [[ ! -s "$step" ]]; then
  echo "could not extract the merge step from $workflow" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr checks")
    printf '%s\n' "${STUB_CHECKS:-[]}"
    ;;
  "pr merge")
    printf '%s\n' "$3" >> "$STUB_MERGED"
    ;;
  *)
    echo "stub gh: unexpected call: $*" >&2
    exit 1
    ;;
esac
GH
chmod +x "$work/bin/gh"

plan='[{"mc":"1.19.2","pr":42,"version":"1.4.0"}]'
fail=0
case_run() {
  local name=$1 checks=$2 want_status=$3 want_merged=$4
  local status
  : > "$work/merged-$name"
  STUB_CHECKS="$checks" STUB_MERGED="$work/merged-$name" PLAN="$plan" REPO=acme/widget \
    PATH="$work/bin:$PATH" bash "$step" > "$work/log-$name" 2>&1
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  if [[ "$(tr -d '\n' < "$work/merged-$name")" != "$want_merged" ]]; then
    echo "FAIL $name: merged '$(cat "$work/merged-$name")', wanted '$want_merged'" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

case_run "every check green" '[{"name":"Merge gate","state":"SUCCESS"},{"name":"Validate PR rules","state":"SKIPPED"}]' 0 "42"
case_run "a check failed" '[{"name":"Merge gate","state":"FAILURE"}]' 1 ""

if (( fail )); then
  exit 1
fi
echo "the release waits for the promotion's checks before merging"
