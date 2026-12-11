#!/usr/bin/env bash
# Pins the pull request gate: every issue a `development` pull request closes has to carry one of
# `Enhancement/major`, `Bug/major`, `Enhancement/minor` or `Bug/minor`.
#
# The release number is derived from those four labels, so an issue with none of them is a branch
# that cannot be shipped. The branch is not closed for it - the required `Merge gate` is red until a
# label is added, and the gate is the only thing that says no.
#
# A branch may name several issues (`development-issue-412+9`), and then every one of them has to be
# labelled: the release carries all of them, and a number derived from one of the two would be wrong.
#
# The step is extracted from pr-validation.yml rather than copied, because a test of a copy keeps
# passing after the workflow changes. Nothing here touches GitHub: `gh` is a stub that answers the
# label question from a file per issue number.
#
#   bash mc-mods-stonecutter/tests/pr-labels.sh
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
# Only the calls the step makes, both `gh api repos/<owner>/<name>/issues/<n>`: the label question
# (`--jq '...join(",")'`, answered from `$STUB_DIR/<n>.labels`) and the affected-version question
# (`--jq .body`, answered from `$STUB_DIR/<n>.body`). Either is empty when its file is absent, which
# is the real API's answer for an unlabelled issue and an empty body.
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
  # `labels` is `n=names;n=names`, the label list of every issue the branch may name; `docs` is the
  # space-separated numbers whose issue form says `docs` and nothing else.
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
