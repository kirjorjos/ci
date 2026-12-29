#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/pr-validation.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

step=$work/changelog.sh
awk '
  /^ *- name: Require pending release notes in CHANGELOG\.md$/ { found = 1 }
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
  echo "could not extract the changelog step from $workflow" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$1" == "api" ]]; then
  case "$2" in
    *"/pulls/7/files")
      cat "$STUB_DIR/files.json"
      exit 0
      ;;
    *"/contents/CHANGELOG.md"*)
      cat "$STUB_DIR/CHANGELOG.md"
      exit 0
      ;;
  esac
fi
echo "stub gh: unexpected call: $*" >&2
exit 1
GH
chmod +x "$work/bin/gh"

fail=0
run() {
  local name=$1 base=$2 files=$3 changelog=$4 want_status=$5 want_text=$6
  local stubdir=$work/stub-$name status
  rm -rf "$stubdir"
  mkdir -p "$stubdir"
  printf '%s\n' "$files" > "$stubdir/files.json"
  printf '%s' "$changelog" > "$stubdir/CHANGELOG.md"
  STUB_DIR="$stubdir" REPO=acme/widget NUMBER=7 HEAD_SHA=abc123 BASE="$base" \
    PATH="$work/bin:$PATH" bash "$step" > "$work/log-$name" 2>&1
  status=$?
  if [[ "$status" != "$want_status" ]]; then
    echo "FAIL $name: exit $status, wanted $want_status:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  if [[ -n "$want_text" ]] && ! grep -qF -- "$want_text" "$work/log-$name"; then
    echo "FAIL $name: wanted '$want_text' in the output:" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
    return
  fi
  echo "ok $name"
}

HEADER=$'# Changelog\n\n<!--\nPending release notes. Write the entries for the *next* release below this comment.\n-->\n'
NOTES=$'# Changelog\n\n<!--\nPending release notes. Write the entries for the *next* release below this comment.\n-->\n\n## Fixed\n- A thing.\n'

run "development PR without CHANGELOG" development '[{"filename":"src/Foo.java"}]' "$NOTES" 1 \
  "changelog policy requires every pull request into development"
run "development PR with header only" development \
  '[{"filename":"src/Foo.java"},{"filename":"CHANGELOG.md"}]' "$HEADER" 1 \
  "CHANGELOG.md has no pending release notes after its header comment"
run "development PR with pending notes" development \
  '[{"filename":"src/Foo.java"},{"filename":"CHANGELOG.md"}]' "$NOTES" 0 \
  "CHANGELOG.md carries pending release notes"
run "main promotion is exempt" main '[{"filename":"gradle.properties"}]' "$HEADER" 0 \
  "is not development"
run "other branch is exempt" feature/some-change '[{"filename":"src/Foo.java"}]' "$HEADER" 0 \
  "is not development"

if (( fail )); then
  exit 1
fi
echo "changelog gate requires pending notes on development pull requests"
