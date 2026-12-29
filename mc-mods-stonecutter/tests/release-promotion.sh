#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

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
    if [[ -n "${STUB_ERROR:-}" ]]; then
      printf '%s\n' "$STUB_ERROR" >&2
      exit "${STUB_STATUS:-1}"
    fi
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

: > "$work/merged-gh failure"
STUB_ERROR="HTTP 401: Bad credentials" STUB_STATUS=1 STUB_MERGED="$work/merged-gh failure" \
  REPO=acme/widget PR=42 PATH="$work/bin:$PATH" bash "$waitstep" > "$work/log-gh failure" 2>&1
status=$?
if [[ "$status" != 1 ]] || ! grep -q "could not read the promotion PR's checks: HTTP 401: Bad credentials" "$work/log-gh failure"; then
  echo "FAIL gh failure: a failed poll must name the error instead of waiting for the grace timeout" >&2
  sed 's/^/  /' "$work/log-gh failure" >&2
  fail=1
else
  echo "ok gh failure"
fi

wait_line=$(grep -nF -- "- name: Wait for the promotion's checks" "$workflow" | cut -d: -f1)
merge_line=$(grep -nF -- "- name: Merge the promotion PR" "$workflow" | cut -d: -f1)
mint_line=$(awk -v wait="$wait_line" 'NR > wait && /- name: Mint an app token/ { print NR; exit }' "$workflow")
token_line=$(awk -v wait="$wait_line" -v merge="$merge_line" '
  NR > wait && NR < merge && /GH_TOKEN: \$\{\{ (github\.token|secrets\.GITHUB_TOKEN) \}\}/ { print NR; exit }
' "$workflow")
if [[ -z "$mint_line" || "$mint_line" -ge "$merge_line" ]]; then
  echo "FAIL token lifetime: the app token must be minted after the wait and before the merge" >&2
  fail=1
fi
if [[ -z "$token_line" ]]; then
  echo "FAIL token lifetime: the wait must poll with the job token, not the app token" >&2
  fail=1
fi
if ! sed -n "${merge_line},$((merge_line + 12))p" "$workflow" |
  grep -qF 'GH_TOKEN: ${{ steps.app.outputs.token }}'; then
  echo "FAIL token lifetime: the merge must still authenticate as the app" >&2
  fail=1
fi
if (( ! fail )); then
  echo "ok token lifetime"
fi

if (( fail )); then
  exit 1
fi
echo "the release waits for the promotion's checks before merging"
