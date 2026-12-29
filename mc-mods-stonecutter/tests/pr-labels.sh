#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/pr-validation.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

step=$work/labels.sh
awk '
  /^ *- name: Require a release label on every issue this branch closes$/ { found = 1 }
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
  echo "could not extract the label step from $workflow" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$1" == "api" ]]; then
  number="${2##*/}"
  case "$*" in
    *".body"*)
      if [[ -f "${STUB_DIR:-}/$number.body" ]]; then
        cat "${STUB_DIR}/$number.body"
      fi
      exit 0
      ;;
  esac
  if [[ -f "${STUB_DIR:-}/$number.labels" ]]; then
    cat "${STUB_DIR}/$number.labels"
  fi
  exit 0
fi
echo "stub gh: unexpected call: $*" >&2
exit 1
GH
chmod +x "$work/bin/gh"

fail=0
run() {
  local name=$1 headref=$2 prbody=$3 labels=$4 want_status=$5 want_text=$6 docs=${7:-}
  local out=$work/out-$name status stubdir
  : > "$out"
  stubdir=$work/labels-$name
  rm -rf "$stubdir"
  mkdir -p "$stubdir"
  local entry number
  while IFS= read -r -d ';' entry; do
    [[ -n "$entry" ]] || continue
    printf '%s' "${entry#*=}" > "$stubdir/${entry%%=*}.labels"
  done <<< "${labels};"
  for number in $docs; do
    printf '### Kind\n\nBug\n\n### Affected Minecraft versions\n\ndocs\n\n### Description\n\ntypo\n' \
      > "$stubdir/$number.body"
  done
  STUB_DIR="$stubdir" REPO=acme/widget HEAD_REF="$headref" BODY="$prbody" NUMBER=7 \
    PATH="$work/bin:$PATH" bash "$step" > "$work/log-$name" 2>&1
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  if [[ -n "$want_text" ]] && ! grep -qF "$want_text" "$work/log-$name"; then
    echo "FAIL $name: wanted '$want_text' in the output:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

run "a new API ships" "development-issue-42" "" "42=unaddressed,Enhancement/minor" 0 ""
run "a breaking fix ships" "development-issue-42" "" "42=Bug/major" 0 ""
run "every issue labelled" "development-issue-42+43" "" "42=Bug/minor;43=Enhancement/major" 0 ""
run "the body names the issue" "feature/change" "Fixes #99" "99=Enhancement/minor" 0 ""
run "an untagged issue blocks" "development-issue-42" "" "42=bug,unaddressed" 1 "#42"
run "one untagged issue blocks" "development-issue-42+43" "" "42=Bug/minor;43=bug" 1 "#43"
run "an issue with no labels at all" "development-issue-42" "" "42=" 1 "#42"
run "no issue named" "development" "" "" 1 "names no issue"
run "a docs issue needs no label" "development-issue-77" "" "77=unaddressed" 0 "" "77"
run "a docs issue does not excuse a bug" "development-issue-42+77" "" "42=bug;77=unaddressed" 1 "#42" "77"

if (( fail )); then
  exit 1
fi
echo "label gate reads the linked issues' labels"
