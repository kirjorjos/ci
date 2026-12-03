#!/usr/bin/env bash
# Pins the release job's wait on the promotion pull request: a promotion runs the whole tree through
# `pr-validation`, and the release merges it only once those checks are green. Without the wait the
# merge happened the moment the pull request existed, so the suite the promotion had just started
# could not have said anything about what was published.
#
# Both steps are extracted from release.yml rather than copied. `gh` is a stub: one call answers the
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

# extract <step name> <destination>
extract() {
  awk -v want="$1" '
    $0 ~ "^ *- name: " want "$" { found = 1 }
    found && !grab && /^ *run: \|$/ { grab = 1; next }
    grab {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^ */)
      if (bodyindent == "") { bodyindent = RLENGTH }
      if (RLENGTH < bodyindent) { exit }
      print substr($0, bodyindent + 1)
    }
  ' "$workflow" > "$2"
}

waitstep=$work/wait.sh
mergestep=$work/merge.sh
extract "Wait for the promotion's checks" "$waitstep"
extract "Merge the promotion PR" "$mergestep"

for step in "$waitstep" "$mergestep"; do
  if [[ ! -s "$step" ]]; then
    echo "could not extract $(basename "$step") from $workflow" >&2
    exit 1
  fi
done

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

fail=0
run() {
  local name=$1 step=$2 checks=$3 want_status=$4 want_merged=$5 status
  : > "$work/merged-$name"
  STUB_CHECKS="$checks" STUB_MERGED="$work/merged-$name" REPO=acme/widget PR=42 \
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

run "every check green" "$waitstep" '[{"name":"Merge gate","state":"SUCCESS"},{"name":"Validate PR rules","state":"SKIPPED"}]' 0 ""
run "a check failed" "$waitstep" '[{"name":"Merge gate","state":"FAILURE"}]' 1 ""
run "the merge runs" "$mergestep" '[]' 0 "42"

if (( fail )); then
  exit 1
fi
echo "the release waits for the promotion's checks before merging"
