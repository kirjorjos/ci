#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/pr-validation.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

step=$work/scope.sh
awk '
  /^ *- name: Read the affected versions$/ { found = 1 }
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
  echo "could not extract the scope step from $workflow" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$1" == "api" ]]; then
  number="${2##*/}"
  if [[ -f "${STUB_DIR:-}/$number" ]]; then
    cat "${STUB_DIR}/$number"
  else
    printf '%s\n' "${STUB_BODY:-}"
  fi
  exit 0
fi
echo "stub gh: unexpected call: $*" >&2
exit 1
GH
chmod +x "$work/bin/gh"

issue_body() {
  printf '### Kind\n\nBug\n\n### Affected Minecraft versions\n\n%s\n\n### Description\n\nlogs\n' "$1"
}

fail=0
run() {
  local name=$1 headref=$2 prbody=$3 issue=$4 want_status=$5 want_line=$6
  local extra=${7:-}
  local out=$work/out-$name status stubdir
  : > "$out"
  stubdir=$work/bodies-$name
  rm -rf "$stubdir"
  mkdir -p "$stubdir"
  local entry
  while IFS= read -r -d ';' entry; do
    [[ -n "$entry" ]] || continue
    printf '%s\n' "${entry#*=}" > "$stubdir/${entry%%=*}"
  done <<<"${extra};"
  STUB_BODY="$issue" STUB_DIR="$stubdir" GITHUB_OUTPUT="$out" REPO=acme/widget \
    HEAD_REF="$headref" BODY="$prbody" NUMBER=7 \
    PATH="$work/bin:$PATH" bash "$step" > "$work/log-$name" 2>&1
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  if [[ -n "$want_line" ]] && ! grep -qx "$want_line" "$out"; then
    echo "FAIL $name: wanted '$want_line' in the outputs:" >&2
    sed 's/^/  /' "$out" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

run "comma list" "development-issue-412" "" "$(issue_body '1.19.2, 1.20.1')" 0 "versions=1.19.2,1.20.1"
run "one per line" "development-issue-9" "" "$(issue_body $'1.19.2\n1.20.1')" 0 "versions=1.19.2,1.20.1"
run "all" "development-issue-3" "" "$(issue_body 'all')" 0 "versions="
run "issue from the body" "feature/some-change" "Fixes #99" "$(issue_body '1.18.2')" 0 "versions=1.18.2"
run "no field" "development-issue-5" "" $'### Kind\n\nBug\n\n### Description\n\ntext\n' 1 ""
run "no issue at all" "development" "" "$(issue_body '1.19.2')" 1 ""
run "two issues union" "development-issue-412+9" "" "$(issue_body '1.19.2, 1.20.1')" 0 \
  "versions=1.19.2,1.20.1,26.3" "9=$(issue_body '26.3')"
run "two issues dedupe" "development-issue-412+7" "" "$(issue_body '1.19.2, 1.20.1')" 0 \
  "versions=1.19.2,1.20.1" "7=$(issue_body '1.20.1')"
run "two issues, one all" "development-issue-412+8" "" "$(issue_body '1.19.2')" 0 \
  "versions=" "8=$(issue_body 'all')"
run "second issue has no field" "development-issue-412+6" "" "$(issue_body '1.19.2')" 1 \
  "" "6=$(printf '### Kind\n\nBug\n')"

if (( fail )); then
  exit 1
fi
echo "scope step reads the linked issue's versions"
