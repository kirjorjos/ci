#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

cleanup=$work/cleanup.sh
awk '
  /name: Resolve the partial release$/ { step = 1 }
  step && /^ *run: \|$/ { grab = 1; match($0, /^ */); indent = RLENGTH; next }
  grab {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^ */)
    if (RLENGTH <= indent) exit
    print substr($0, indent + 1)
  }
' "$workflow" > "$cleanup"

if [[ ! -s "$cleanup" ]]; then
  echo "::error::$workflow: could not extract the cleanup step" >&2
  exit 1
fi

if grep -qF 'environment: release' "$workflow"; then
  echo "::error::$workflow: the publish job still names the release approval environment" >&2
  exit 1
fi
publish_line=$(grep -nF './gradlew publish --no-daemon --console=plain' "$workflow" | cut -d: -f1 | head -1)
finalize_line=$(grep -nF 'gh release edit "$TAG" --repo "$REPO" --draft=false' "$workflow" | cut -d: -f1 | head -1)
if [[ -z "$publish_line" || -z "$finalize_line" || "$finalize_line" -lt "$publish_line" ]]; then
  echo "::error::$workflow: the release is marked published before the Gradle publish step finishes" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state=${FAKE_STATE:?}
log=$state/calls.jsonl

record() {
  local mode=$1; shift
  local args
  args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -nc --arg mode "$mode" --argjson args "$args" --arg token "${GH_TOKEN:-}" \
    '{mode:$mode,args:$args,token:$token}' >> "$log"
}

record_extra() {
  local mode=$1 extra=$2; shift 2
  local args
  args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -nc --arg mode "$mode" --argjson args "$args" --arg token "${GH_TOKEN:-}" \
    --argjson extra "$extra" \
    '({mode:$mode,args:$args,token:$token} + $extra)' >> "$log"
}

blob_sha() {
  local f=$1 len
  if [[ -f $f ]]; then len=$(wc -c < "$f"); else len=0; fi
  { printf 'blob %d\0' "$len"; [[ -f $f ]] && cat "$f"; } | sha1sum | cut -d' ' -f1
}

[[ $# -gt 0 ]] || { echo "stub gh: no arguments" >&2; exit 1; }
mode=$1; shift

case "$mode" in
  release)
    command=${1:-}; tag=${2:-}
    if [[ ! -f $state/release.json ]]; then
      echo '{"state":"none"}' > "$state/release.json"
    fi
    rstate=$(jq -r .state "$state/release.json")
    if [[ $command == view ]]; then
      if [[ $rstate == none ]]; then echo "release not found" >&2; exit 1; fi
      draft=false; [[ $rstate == draft ]] && draft=true
      jq -nc --arg tag "$tag" --argjson draft "$draft" '{isDraft:$draft,tagName:$tag}'
      record release view "$tag"
      exit 0
    fi
    if [[ $command == delete ]]; then
      if [[ $rstate != draft ]]; then echo "stub gh: deleting a non-draft release" >&2; exit 1; fi
      echo '{"state":"none"}' > "$state/release.json"
      record release delete "$tag"
      exit 0
    fi
    echo "stub gh: unsupported release command $command" >&2; exit 1 ;;
  pr)
    command=${1:-}
    if [[ $command == list ]]; then
      [[ -f $state/open-prs.json ]] && cat "$state/open-prs.json" || echo '[]'
      record pr list
      exit 0
    fi
    if [[ $command == close ]]; then
      number=$2
      [[ -f $state/open-prs.json ]] || echo '[]' > "$state/open-prs.json"
      jq -c --argjson n "$number" '[.[] | select(.number != $n)]' "$state/open-prs.json" > "$state/open-prs.tmp"
      mv "$state/open-prs.tmp" "$state/open-prs.json"
      record pr close "$@"
      exit 0
    fi
    echo "stub gh: unsupported pr command $command" >&2; exit 1 ;;
  issue)
    command=${1:-}
    if [[ $command == list ]]; then
      [[ -f $state/issues.json ]] || echo '[]' > "$state/issues.json"
      jq -c '[.[] | {number: .}]' "$state/issues.json"
      record issue list "$@"
      exit 0
    fi
    if [[ $command == edit || $command == close ]]; then
      number=$2
      [[ -f $state/issues.json ]] || echo '[]' > "$state/issues.json"
      jq -c --argjson n "$number" '[.[] | select(. != $n)]' "$state/issues.json" > "$state/issues.tmp"
      mv "$state/issues.tmp" "$state/issues.json"
      record issue "$@"
      exit 0
    fi
    echo "stub gh: unsupported issue command $command" >&2; exit 1 ;;
  label)
    record label "$@"
    exit 0 ;;
  api) ;;
  *) echo "stub gh: unsupported command $mode" >&2; exit 1 ;;
esac

method=GET; path=""; input=""; raw=0; declare -A form=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X|--method) method=$(tr '[:lower:]' '[:upper:]' <<<"${2:-GET}"); shift 2 ;;
    --input) input=${2:-}; shift 2 ;;
    -H) [[ ${2:-} == *vnd.github.raw* ]] && raw=1; shift 2 ;;
    -f)
      key=${2%%=*}; value=${2#*=}
      form[$key]=$value
      shift 2 ;;
    --repo) shift 2 ;;
    -*) shift ;;
    *) [[ -z $path ]] && path=$1; shift ;;
  esac
done
[[ -n $path ]] || { echo "stub gh: no API path" >&2; exit 1; }

if [[ $path =~ ^repos/[^/]+/[^/]+/contents/([^?]+)(\?ref=([^&]*))? ]]; then
  name=$(basename "${BASH_REMATCH[1]}")
  ref=${BASH_REMATCH[3]:-}
  if [[ $name == gradle.properties ]]; then
    if [[ $ref == main ]]; then target=$state/main-gradle.properties; else target=$state/gradle.properties; fi
  elif [[ $name == CHANGELOG.md ]]; then
    target=$state/CHANGELOG.md
  else
    echo "stub gh: unsupported content path $path" >&2; exit 1
  fi
  if [[ $method == PUT ]]; then
    jq -r .content "$input" | base64 -d > "$target"
    text=$(cat "$target")
    version=$(sed -n 's/^widget\.version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$target" | head -1)
    extra=$(jq -nc --arg path "$name" --arg version "$version" \
      --arg message "$(jq -r '.message // ""' "$input")" --arg content "$text" \
      '{path:$path,version:$version,message:$message,content:$content}')
    record_extra api "$extra" "$@"
    echo '{"commit": {"sha": "new"}}'
    exit 0
  fi
  if [[ $method != GET ]]; then echo "stub gh: unsupported method $method $path" >&2; exit 1; fi
  [[ -f $target ]] || { echo "Not Found (HTTP 404)" >&2; exit 1; }
  sha=$(blob_sha "$target")
  record api "$@"
  if [[ $raw == 1 ]]; then cat "$target"; exit 0; fi
  content=$(base64 -w0 "$target")
  jq -nc --arg sha "$sha" --arg content "$content" \
    '{sha:$sha,content:$content,encoding:"base64"}'
  exit 0
fi

if [[ $path =~ ^repos/[^/]+/[^/]+/git/refs?/tags/([^/]+) ]]; then
  tag=${BASH_REMATCH[1]}
  [[ -f $state/tags.json ]] || echo '[]' > "$state/tags.json"
  if [[ $method == DELETE ]]; then
    if jq -e --arg t "$tag" 'index($t) != null' "$state/tags.json" >/dev/null; then
      jq -c --arg t "$tag" '[.[] | select(. != $t)]' "$state/tags.json" > "$state/tags.tmp"
      mv "$state/tags.tmp" "$state/tags.json"
      record api DELETE "$tag"
      exit 0
    fi
    echo "Not Found (HTTP 404)" >&2; exit 1
  fi
  if [[ $method == GET ]]; then
    if jq -e --arg t "$tag" 'index($t) != null' "$state/tags.json" >/dev/null; then
      record api GET "$tag"
      jq -nc --arg tag "$tag" '{ref:("refs/tags/" + $tag)}'
      exit 0
    fi
    echo "Not Found (HTTP 404)" >&2; exit 1
  fi
fi

if [[ $path =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/comments\?per_page=100$ && $method == GET ]]; then
  issue=${BASH_REMATCH[1]}
  [[ -f $state/comments.json ]] || echo '{}' > "$state/comments.json"
  jq -c --arg i "$issue" '.[$i] // []' "$state/comments.json"
  record api "$@"
  exit 0
fi

if [[ $path =~ ^repos/[^/]+/[^/]+/issues/([0-9]+)/comments$ && $method == POST ]]; then
  issue=${BASH_REMATCH[1]}
  [[ -f $state/comments.json ]] || echo '{}' > "$state/comments.json"
  body=${form[body]:-}
  jq -c --arg i "$issue" --arg b "$body" '.[$i] = ((.[$i] // []) + [{body:$b}])' \
    "$state/comments.json" > "$state/comments.tmp"
  mv "$state/comments.tmp" "$state/comments.json"
  extra=$(jq -nc --arg body "$body" '{body:$body}')
  record_extra api "$extra" "$@"
  echo '{"id": 1}'
  exit 0
fi

echo "stub gh: nothing handles $method $path" >&2
exit 1
STUB
chmod +x "$work/bin/gh"

reset_case() {
  printf 'widget.version=1.0.0\n' > "$state/gradle.properties"
  printf 'widget.version=1.0.0\n' > "$state/main-gradle.properties"
  printf '# Changelog\n\n<!--\nPending notes.\n-->\n' > "$state/CHANGELOG.md"
  printf '[]\n' > "$state/open-prs.json"
  printf '[]\n' > "$state/issues.json"
  printf '{"state":"none"}\n' > "$state/release.json"
  printf '[]\n' > "$state/tags.json"
  printf '{}\n' > "$state/comments.json"
  : > "$state/calls.jsonl"
}

run_case() {
  local name=$1 plan=$2
  local out status
  out=$(cd "$work" && env \
    REPO=acme/widget \
    GH_TOKEN=stub-default-token \
    APP_TOKEN=stub-app-token \
    PLAN="$plan" \
    FAKE_STATE="$state" \
    PATH="$work/bin:$PATH" \
    bash "$cleanup" 2>&1)
  status=$?
  if (( status != 0 )); then
    echo "FAIL $name: cleanup exited $status" >&2
    printf '%s\n' "$out" >&2
    return 1
  fi
  return 0
}

fail=0
calls=$state/calls.jsonl

reset_case
printf 'widget.version=1.1.0\n' > "$state/gradle.properties"
printf '[{"number": 7}]\n' > "$state/open-prs.json"
run_case "unmerged promotion" '' || fail=1
if (( $(jq -s '[.[] | select(.mode == "pr" and .args[0] == "close")] | length' "$calls") != 1 )); then
  echo "::error::unmerged promotion: the open promotion PR was not closed" >&2; fail=1
fi
if [[ "$(cat "$state/gradle.properties")" != "widget.version=1.0.0" ]]; then
  echo "::error::unmerged promotion: development's version was not put back to 1.0.0" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "api" and .path == "gradle.properties" and .token != "stub-app-token")' "$calls" >/dev/null; then
  echo "::error::unmerged promotion: the version restore did not use the app token" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "release" and .args[0] == "delete") or any(.[]; .mode == "api" and .args[0] == "DELETE")' "$calls" >/dev/null; then
  echo "::error::unmerged promotion: cleanup deleted a release or tag that did not exist" >&2; fail=1
fi

reset_case
printf 'widget.version=1.1.0\n' > "$state/gradle.properties"
printf 'widget.version=1.1.0\n' > "$state/main-gradle.properties"
run_case "merged packaging failure" '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}' || fail=1
if jq -e -s 'any(.[]; .mode == "api" and .path == "gradle.properties")' "$calls" >/dev/null; then
  echo "::error::merged packaging failure: cleanup rewrote the promoted version" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "release" and .args[0] == "delete") or any(.[]; .mode == "pr" and .args[0] == "close")' "$calls" >/dev/null; then
  echo "::error::merged packaging failure: cleanup removed state that was not there" >&2; fail=1
fi

reset_case
printf 'widget.version=1.1.0\n' > "$state/gradle.properties"
printf 'widget.version=1.1.0\n' > "$state/main-gradle.properties"
printf '{"state":"draft"}\n' > "$state/release.json"
printf '["v1.1.0"]\n' > "$state/tags.json"
run_case "failed publish draft" '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}' || fail=1
if (( $(jq -s '[.[] | select(.mode == "release" and .args[0] == "delete")] | length' "$calls") != 1 )); then
  echo "::error::failed publish draft: cleanup did not delete the draft release" >&2; fail=1
fi
if [[ "$(jq -c . "$state/tags.json")" != "[]" ]]; then
  echo "::error::failed publish draft: cleanup did not delete the pushed tag" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "api" and .path == "gradle.properties")' "$calls" >/dev/null; then
  echo "::error::failed publish draft: cleanup reverted the promoted version" >&2; fail=1
fi

reset_case
printf 'widget.version=1.1.0\n' > "$state/gradle.properties"
printf 'widget.version=1.1.0\n' > "$state/main-gradle.properties"
printf '{"state":"published"}\n' > "$state/release.json"
printf '["v1.1.0"]\n' > "$state/tags.json"
printf '[12]\n' > "$state/issues.json"
printf '# Changelog\n\n<!--\nPending notes.\n-->\n\n## Added\n- A new thing.\n' > "$state/CHANGELOG.md"
run_case "published close-issues failure" '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}' || fail=1
if jq -e -s 'any(.[]; .mode == "release" and .args[0] == "delete")' "$calls" >/dev/null; then
  echo "::error::published release: cleanup deleted a release that had published" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "api" and .args[0] == "DELETE")' "$calls" >/dev/null; then
  echo "::error::published release: cleanup deleted a published tag" >&2; fail=1
fi
if (( $(jq -s '[.[] | select(.mode == "issue" and .args[0] == "close")] | length' "$calls") == 0 )); then
  echo "::error::published release: cleanup did not close the shipped fixed-in-dev issue" >&2; fail=1
fi
if ! jq -e '.["12"] // [] | any(.body | contains("v1.1.0"))' "$state/comments.json" >/dev/null; then
  echo "::error::published release: no shipped marker was posted on the issue" >&2; fail=1
fi
changelog=$(cat "$state/CHANGELOG.md")
if [[ "$changelog" == *"A new thing"* || "$changelog" != "# Changelog"* ]]; then
  echo "::error::published release: cleanup did not clear the pending changelog notes" >&2; fail=1
fi
if jq -e -s 'any(.[]; .mode == "api" and (.path == "gradle.properties" or .path == "CHANGELOG.md") and .token != "stub-app-token")' "$calls" >/dev/null; then
  echo "::error::published release: cleanup wrote without the app token" >&2; fail=1
fi

if (( fail )); then
  exit 1
fi
echo "cleanup ok: failed runs resolve to a clean, resumable state"
