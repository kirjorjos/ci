#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

prepare=$work/prepare.sh
awk '
  /name: Preflight, bump and promote$/ { step = 1 }
  step && /^ *run: \|$/ { grab = 1; match($0, /^ */); indent = RLENGTH; next }
  grab {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^ */)
    if (RLENGTH <= indent) exit
    print substr($0, indent + 1)
  }
' "$workflow" > "$prepare"

if ! grep -qF 'put back' "$prepare"; then
  echo "::error::$workflow: the prepare step no longer carries the rollback this test pins"
  exit 1
fi

cat > "$state/gradle.properties" <<'EOF'
widget.version=0.0.5
EOF
printf '# Changelog\n\nAdd a thing\n' > "$state/CHANGELOG.md"
printf '{"release": {"docs": false}}\n' > "$state/metadata.json"
: > "$state/puts.jsonl"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state=${FAKE_STATE:?}
writes_log=$state/puts.jsonl

die() { echo "gh: $*" >&2; exit 1; }
blob_sha() {
  local f=$1 len
  len=$(wc -c < "$f")
  { printf 'blob %d\0' "$len"; cat "$f"; } | sha1sum | cut -d' ' -f1
}

[[ $# -gt 0 ]] || die "no arguments"
mode=$1; shift

case "$mode" in
  label) exit 0 ;;
  run) echo "[]"; exit 0 ;;
  release)
    if [[ ${1:-} == view ]]; then exit 0; fi
    die "unsupported release command ${1:-}" ;;
  issue)
    if [[ ${1:-} == list ]]; then
      echo '[{"number": 12, "title": "x", "labels": [{"name": "Bug/minor"}]}]'
      exit 0
    fi
    die "unsupported issue command ${1:-}" ;;
  pr)
    command=${1:-}
    if [[ $command == list ]]; then echo "[]"; exit 0; fi
    if [[ $command == create ]]; then die "pull request creation failed (HTTP 403)"; fi
    die "unsupported pr command $command" ;;
  api) ;;
  *) die "unsupported command $mode" ;;
esac

method=GET; path=""; input=""; raw=0; jq_expr=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jq) jq_expr=${2:-}; shift 2 ;;
    -X|--method) method=$(tr '[:lower:]' '[:upper:]' <<<"${2:-GET}"); shift 2 ;;
    -H) [[ ${2:-} == *vnd.github.raw* ]] && raw=1; shift 2 ;;
    --input) input=${2:-}; shift 2 ;;
    --repo) shift 2 ;;
    -*) shift ;;
    *) [[ -z $path ]] && path=$1; shift ;;
  esac
done
[[ -n $path ]] || die "no API path"
if [[ $path =~ ^repos/[^/]+/[^/]+/contents/([^?]+) ]]; then
  target=$state/$(basename "${BASH_REMATCH[1]}")
  if [[ $method == PUT ]]; then
    text=$(jq -r .content "$input" | base64 -d)
    current_sha=""
    [[ -f $target ]] && current_sha=$(blob_sha "$target")
    wanted=$(jq -r '.sha // ""' "$input")
    if [[ "$wanted" != "$current_sha" ]]; then
      die "$(basename "$target"): sha does not match the file (HTTP 409)"
    fi
    printf '%s' "$text" > "$target"
    version=$(sed -n 's/^widget\.version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$target" | head -1)
    jq -nc --arg version "$version" --arg token "${GH_TOKEN:-}" \
      '{version:$version,token:$token}' >> "$writes_log"
    echo '{"commit": {"sha": "commit-new"}}'
    exit 0
  fi
  if [[ $method != GET ]]; then die "nothing handles $method $path"; fi
  [[ -f $target ]] || die "Not Found (HTTP 404)"
  if [[ $raw == 1 ]]; then cat "$target"; exit 0; fi
  sha=$(blob_sha "$target")
  content=$(base64 -w0 "$target")
  text=$(jq -nc --arg sha "$sha" --arg content "$content" \
    '{sha:$sha,content:$content,encoding:"base64"}')
  if [[ -n "$jq_expr" ]]; then jq -r "$jq_expr" <<<"$text"; else printf '%s\n' "$text"; fi
  exit 0
fi
die "nothing handles $method $path"
STUB

cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *--exit-code*--tags*) exit 1 ;;
  *--exit-code*--heads*) exit 0 ;;
  *for-each-ref*) echo "v0.0.5"; exit 0 ;;
  log\ --oneline*) echo "abc1234 Add the thing"; exit 0 ;;
  *ls-remote*) printf 'base-sha\trefs/heads/development\n'; exit 0 ;;
esac
exit 0
STUB
chmod +x "$work/bin/gh" "$work/bin/git"

out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  GITHUB_OUTPUT="$work/output" \
  PATH="$work/bin:$PATH" \
  bash "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
printf '%s\n' "$out" > "$work/out.log"

if (( status == 0 )); then
  echo "::error::the prepare step exited 0 even though creating its pull request failed"
  exit 1
fi

fail=0
versions=$(jq -cs '[.[].version]' "$state/puts.jsonl")
if [[ "$versions" != '["0.0.6","0.0.5"]' ]]; then
  echo "::error::content writes were $versions, expected [\"0.0.6\", \"0.0.5\"] (the bump, then the same version put back)" >&2
  fail=1
fi
if jq -e -s 'any(.[]; .token != "stub-app-token")' "$state/puts.jsonl" >/dev/null; then
  echo "::error::a content write did not use the app token" >&2
  fail=1
fi
final=$(sed -n 's/^widget\.version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$state/gradle.properties" | head -1)
if [[ "$final" != "0.0.5" ]]; then
  echo "::error::the branch ends at version '$final', not the 0.0.5 the step found" >&2
  fail=1
fi
for expected in "::error::prepare failed:" "version 0.0.5 put back"; do
  if ! grep -qF "$expected" "$work/out.log"; then
    echo "::error::missing from the prepare step's output: $expected" >&2
    fail=1
  fi
done
if grep -qF "the version stays incremented" "$work/out.log"; then
  echo "::error::the step reported that it could not restore the version" >&2
  fail=1
fi
if (( fail )); then
  exit 1
fi
echo "rollback ok: 0.0.6 written, pull request refused, 0.0.5 put back"
