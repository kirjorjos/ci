#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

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

clearstep=$work/clear.sh
extract "Clear the pending release notes" "$clearstep"
if [[ ! -s "$clearstep" ]]; then
  echo "::error::$workflow: could not extract the changelog reset step" >&2
  exit 1
fi

cat > "$state/CHANGELOG.md" <<'EOF'

<!--
Pending release notes. Write the entries for the *next* release below this comment.
-->

- A new thing.
EOF

cat > "$work/expected.md" <<'EOF'

<!--
Pending release notes. Write the entries for the *next* release below this comment.
-->
EOF

: > "$state/writes.jsonl"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state=${FAKE_STATE:?}
log=$state/writes.jsonl

[[ $# -gt 0 ]] || { echo "stub gh: no arguments" >&2; exit 1; }
[[ $1 == api ]] || { echo "stub gh: unsupported command $1" >&2; exit 1; }
shift

method=GET; path=""; input=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X|--method) method=$(tr '[:lower:]' '[:upper:]' <<<"${2:-GET}"); shift 2 ;;
    --input) input=${2:-}; shift 2 ;;
    --repo) shift 2 ;;
    -*) shift ;;
    *) [[ -z $path ]] && path=$1; shift ;;
  esac
done
[[ -n $path ]] || { echo "stub gh: no API path" >&2; exit 1; }
if [[ $path =~ ^repos/[^/]+/[^/]+/contents/([^?]+) ]]; then
  target=$state/$(basename "${BASH_REMATCH[1]}")
else
  echo "stub gh: unsupported API path $path" >&2
  exit 1
fi

blob_sha() {
  local f=$1 len
  if [[ -f $f ]]; then len=$(wc -c < "$f"); else len=0; fi
  { printf 'blob %d\0' "$len"; [[ -f $f ]] && cat "$f"; } | sha1sum | cut -d' ' -f1
}

if [[ $method == PUT ]]; then
  wanted=$(jq -r '.sha // ""' "$input")
  current=$(blob_sha "$target")
  if [[ "$wanted" != "$current" ]]; then
    echo "$(basename "$target"): sha does not match the file (HTTP 409)" >&2
    exit 1
  fi
  jq -r .content "$input" | base64 -d > "$target"
  text=$(cat "$target")
  jq -nc --arg message "$(jq -r '.message // ""' "$input")" \
    --arg branch "$(jq -r '.branch // ""' "$input")" \
    --arg content "$text" --arg token "${GH_TOKEN:-}" \
    '{message:$message,branch:$branch,content:$content,token:$token}' >> "$log"
  echo '{"commit": {"sha": "new"}}'
  exit 0
fi
if [[ $method != GET ]]; then
  echo "stub gh: nothing handles $method $path" >&2
  exit 1
fi
[[ -f $target ]] || { echo "Not Found (HTTP 404)" >&2; exit 1; }
sha=$(blob_sha "$target")
content=$(base64 -w0 "$target")
jq -nc --arg sha "$sha" --arg content "$content" \
  '{sha:$sha,content:$content,encoding:"base64"}'
STUB
chmod +x "$work/bin/gh"

fail=0
run_clear() {
  local name=$1 status
  : > "$state/writes.jsonl"
  (cd "$work" && env \
    REPO=acme/widget \
    DEV=development \
    PLAN='{"version":"7.0.0","tag":"v7.0.0"}' \
    GH_TOKEN=stub-app-token \
    FAKE_STATE="$state" \
    PATH="$work/bin:$PATH" \
    bash "$clearstep") > "$work/log-$name" 2>&1
  status=$?
  if (( status != 0 )); then
    echo "::error::$name: the reset step exited $status" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
  fi
}

run_clear first
if (( fail )); then
  exit 1
fi
if ! diff -u "$work/expected.md" "$state/CHANGELOG.md"; then
  echo "::error::the reset did not leave CHANGELOG.md as the header-only scratchpad" >&2
  fail=1
fi

run_clear second
if (( fail )); then
  exit 1
fi

if [[ -s "$state/writes.jsonl" ]]; then
  echo "::error::a second run over an already-clear changelog wrote $(wc -l < "$state/writes.jsonl") time(s), expected none" >&2
  fail=1
fi
if ! grep -qF "changelog already clear" "$work/log-second"; then
  echo "::error::the already-clear run did not report that the changelog was clear" >&2
  fail=1
fi
if (( fail )); then
  exit 1
fi

printf '%s' "$(cat "$work/expected.md")" > "$state/CHANGELOG.md"
printf '\n## Fixed\n- A thing.\n' >> "$state/CHANGELOG.md"
run_clear metadata
if (( fail )); then
  exit 1
fi
writes=$(jq -s '.' "$state/writes.jsonl")
count=$(jq 'length' <<<"$writes")
if [[ "$count" != 1 ]]; then
  echo "::error::expected one write, got $count: $writes" >&2
  fail=1
elif [[ "$(jq -r '.[0].message' <<<"$writes")" != "Clear the release notes after v7.0.0" ]]; then
  echo "::error::commit message was $(jq -r '.[0].message' <<<"$writes")" >&2
  fail=1
elif [[ "$(jq -r '.[0].branch' <<<"$writes")" != "development" ]]; then
  echo "::error::write went to the wrong branch" >&2
  fail=1
elif [[ "$(jq -r '.[0].token' <<<"$writes")" != "stub-app-token" ]]; then
  echo "::error::write did not use the app token" >&2
  fail=1
elif [[ "$(jq -r '.[0].content' <<<"$writes")" != "$(cat "$work/expected.md")" ]]; then
  echo "::error::the written content does not match the header-only changelog" >&2
  fail=1
fi
if ! grep -qF "release notes cleared after v7.0.0" "$work/log-metadata"; then
  echo "::error::the reset did not report the cleared version" >&2
  fail=1
fi
if (( fail )); then
  exit 1
fi
echo "changelog reset ok: development is left with the header after publish, idempotently"
