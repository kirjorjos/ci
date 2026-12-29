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

if [[ ! -s "$prepare" ]]; then
  echo "::error::$workflow: could not extract the prepare step" >&2
  exit 1
fi

cat > "$state/gradle.properties" <<'EOF'
widget.version=6.0.0
EOF
printf 'widget.version=4.0.1\n' > "$state/main-gradle.properties"
printf '# Changelog\n\nAdd a thing\n' > "$state/CHANGELOG.md"
: > "$state/calls.jsonl"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state=${FAKE_STATE:?}
log=$state/calls.jsonl

record() {
  local call=$1; shift
  local args
  args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -nc --arg call "$call" --argjson args "$args" --arg token "${GH_TOKEN:-}" \
    '{call:$call,args:$args,token:$token}' >> "$log"
}

emit() {
  local text=$1 jq_expr=${2:-}
  if [[ -z "$jq_expr" ]]; then printf '%s' "$text"; return 0; fi
  if ! jq -r "$jq_expr" <<<"$text"; then return 1; fi
}

[[ $# -gt 0 ]] || { echo "stub gh: no arguments" >&2; exit 1; }
mode=$1; shift

case "$mode" in
  label) exit 0 ;;
  run) echo "[]"; exit 0 ;;
  release)
    if [[ ${1:-} == view ]]; then
      tag=${2:-}
      tags=(v4.0.1)
      [[ ${FAKE_TAG_EXISTS:-0} == 1 ]] && tags=(v5.0.0 v4.0.1)
      found=0
      for t in "${tags[@]}"; do [[ $t == "$tag" ]] && found=1; done
      if [[ $found == 0 ]]; then echo "release not found" >&2; exit 1; fi
      if [[ $tag == v5.0.0 && ${FAKE_RELEASE_EXISTS:-1} == 0 ]]; then echo "release not found" >&2; exit 1; fi
      exit 0
    fi
    echo "gh: unsupported release command ${1:-}" >&2; exit 1 ;;
  issue)
    if [[ ${1:-} == list ]]; then echo "${FAKE_ISSUES:-[]}"; exit 0; fi
    echo "gh: unsupported issue command ${1:-}" >&2; exit 1 ;;
  pr)
    command=${1:-}; shift || true
    case "$command" in
      list) echo "${FAKE_PR_LIST:-[]}" ;;
      checks) echo "${FAKE_CHECKS:-[]}" ;;
      edit) record "pr edit" edit "$@" ;;
      create) record "pr create" create "$@"; echo "https://github.com/acme/widget/pull/7" ;;
      view) printf '{"isDraft": %s}\n' "${FAKE_DRAFT:-true}" ;;
      ready) record "pr ready" ready "$@" ;;
      *) echo "gh: unsupported pr command $command" >&2; exit 1 ;;
    esac
    exit 0 ;;
  api) ;;
  *) echo "gh: unsupported command $mode" >&2; exit 1 ;;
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
[[ -n $path ]] || { echo "gh: no API path" >&2; exit 1; }

if [[ $path =~ ^repos/[^/]+/[^/]+/contents/([^?]+)(\?ref=([^&]*))? ]]; then
  name=$(basename "${BASH_REMATCH[1]}")
  ref=${BASH_REMATCH[3]:-}
  target=$state/$name
  if [[ $name == gradle.properties && $ref == main ]]; then target=$state/main-gradle.properties; fi
  if [[ $method == PUT ]]; then
    text=$(jq -r .content "$input" | base64 -d)
    printf '%s' "$text" > "$target"
    version=$(sed -n 's/^widget\.version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$target" | head -1)
    jq -nc --arg version "$version" --arg token "${GH_TOKEN:-}" \
      '{call:"version write",version:$version,token:$token}' >> "$log"
    echo '{"commit": {"sha": "commit-new"}}'
    exit 0
  fi
  if [[ $method != GET ]]; then echo "gh: nothing handles $method $path" >&2; exit 1; fi
  [[ -f $target ]] || { echo "Not Found" >&2; exit 1; }
  if [[ $raw == 1 ]]; then cat "$target"; exit 0; fi
  len=$(wc -c < "$target")
  sha=$( { printf 'blob %d\0' "$len"; cat "$target"; } | sha1sum | cut -d' ' -f1 )
  content=$(base64 -w0 "$target")
  text=$(jq -nc --arg sha "$sha" --arg content "$content" \
    '{sha:$sha,content:$content,encoding:"base64"}')
  emit "$text" "$jq_expr"
  exit 0
fi
echo "gh: nothing handles $method $path" >&2
exit 1
STUB

cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *--exit-code*--tags*) [ "${FAKE_TAG_EXISTS:-0}" = 1 ] && exit 0 || exit 1 ;;
  *--exit-code*--heads*) exit 0 ;;
  *for-each-ref*) if [ "${FAKE_TAG_EXISTS:-0}" = 1 ]; then printf 'v5.0.0\nv4.0.1\n'; else echo "v4.0.1"; fi; exit 0 ;;
  log\ --oneline*) echo "abc1234 Add the thing"; exit 0 ;;
  *ls-remote*) printf 'base-sha\trefs/heads/development\n'; exit 0 ;;
esac
exit 0
STUB
chmod +x "$work/bin/gh" "$work/bin/git"

rm -f /tmp/plan.json
: > "$work/output"
out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  FAKE_ISSUES='[{"number": 12, "title": "x", "labels": [{"name": "Enhancement/major"}]}]' \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  GITHUB_OUTPUT="$work/output" \
  PATH="$work/bin:$PATH" \
  bash "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"

if (( status != 0 )); then
  echo "::error::the prepare step exited $status; a major bump of v4.0.1 with the tree declaring 6.0.0 should release 5.0.0" >&2
  exit 1
fi

fail=0
calls=$state/calls.jsonl
writes=$(jq -s '[.[] | select(.call == "version write")]' "$calls")
versions=$(jq -c '[.[].version]' <<<"$writes")
[[ "$versions" == '["5.0.0"]' ]] || {
  echo "::error::version writes were $versions, expected [\"5.0.0\"]: the bump comes from the v4.0.1 tag, not from the 6.0.0 the tree happens to declare" >&2
  fail=1
}
if jq -e '.[] | select(.token != "stub-app-token")' <<<"$writes" >/dev/null; then
  echo "::error::the version write did not use the app token" >&2
  fail=1
fi
final=$(sed -n 's/^widget\.version[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$state/gradle.properties" | head -1)
[[ "$final" == "5.0.0" ]] || {
  echo "::error::the branch ends at version '$final', not the 5.0.0 a major bump of v4.0.1 releases" >&2
  fail=1
}
creates=$(jq -s '[.[] | select(.call == "pr create")]' "$calls")
create_count=$(jq 'length' <<<"$creates")
[[ "$create_count" == 1 ]] || {
  echo "::error::opened $create_count promotion pull requests, expected 1" >&2
  fail=1
}
if (( create_count == 1 )) && ! jq -e '.[0].args | index("--draft") != null' <<<"$creates" >/dev/null; then
  echo "::error::the promotion was not opened as a draft, so marking it ready cannot be what starts its suite" >&2
  fail=1
fi
readies=$(jq -s '[.[] | select(.call == "pr ready")]' "$calls")
ready_count=$(jq 'length' <<<"$readies")
[[ "$ready_count" == 1 ]] || {
  echo "::error::marked the promotion ready $ready_count time(s), expected once" >&2
  fail=1
}
if (( ready_count >= 1 )); then
  if ! jq -e '.[0].token == "stub-app-token"' <<<"$readies" >/dev/null; then
    echo "::error::\`pr ready\` did not use the app token" >&2
    fail=1
  fi
  if jq -e '.[0].args | index("--undo") != null' <<<"$readies" >/dev/null; then
    echo "::error::\`pr ready\` was called with --undo; a fresh draft is already a draft" >&2
    fail=1
  fi
fi
for pair in version:5.0.0 tag:v5.0.0 current:4.0.1; do
  field=${pair%%:*}; want=${pair#*:}
  got=$(jq -r ".$field" /tmp/plan.json)
  [[ "$got" == "$want" ]] || { echo "::error::plan $field is $got, expected $want" >&2; fail=1; }
done
(( fail == 0 )) && echo "bump ok: v4.0.1 + major = 5.0.0, promotion opened as a draft and marked ready by the app"

: > "$state/calls.jsonl"
out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  FAKE_ISSUES='[{"number": 12, "title": "x", "labels": [{"name": "Enhancement/major"}]}]' \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  FAKE_PR_LIST='[{"number": 7, "url": "https://github.com/acme/widget/pull/7"}]' \
  FAKE_CHECKS='[{"name": "Merge gate", "state": "PENDING"}]' \
  FAKE_DRAFT=false \
  GITHUB_OUTPUT="$work/output" \
  PATH="$work/bin:$PATH" \
  bash "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::re-dispatching an existing promotion exited $status" >&2
  exit 1
fi

if jq -e -s 'any(.[]; .call == "pr ready")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::a promotion that already reports checks was marked ready again; that cancels the suite it is in the middle of and restarts it" >&2
  fail=1
fi
edits=$(jq -s '[.[] | select(.call == "pr edit")]' "$state/calls.jsonl")
edit_count=$(jq 'length' <<<"$edits")
[[ "$edit_count" == 1 ]] || { echo "::error::edited the existing promotion $edit_count time(s), expected once" >&2; fail=1; }
if (( edit_count >= 1 )) && ! jq -e '.[0].args | index("Release v5.0.0") != null' <<<"$edits" >/dev/null; then
  echo "::error::the existing promotion was not retitled to v5.0.0" >&2
  fail=1
fi
if jq -e -s 'any(.[]; .call == "pr create")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::opened a second promotion while one was already open" >&2
  fail=1
fi
(( fail == 0 )) && echo "re-dispatch ok: the running suite is left alone and the promotion is retitled"

printf 'widget.version=5.0.0\n' > "$state/gradle.properties"
printf 'widget.version=5.0.0\n' > "$state/main-gradle.properties"
: > "$state/calls.jsonl"
rm -f /tmp/plan.json
out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  FAKE_ISSUES='[{"number": 12, "title": "x", "labels": [{"name": "Enhancement/major"}]}]' \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  FAKE_PR_LIST='[]' \
  GITHUB_OUTPUT="$work/output" \
  PATH="$work/bin:$PATH" \
  bash "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::a dispatch onto a main that already declares the version exited $status" >&2
  exit 1
fi

if jq -e -s 'any(.[]; .call == "pr create")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::opened a promotion for a release \`main\` already carries; that promotion changes nothing and its matrix runs for two hours over an empty diff" >&2
  fail=1
fi
if jq -e -s 'any(.[]; .call == "version write")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::wrote the version again on a release whose promotion already merged" >&2
  fail=1
fi
[[ "$(jq -r '.pr' /tmp/plan.json)" == "null" ]] || { echo "::error::plan carries a promotion; a resumed release has none" >&2; fail=1; }
for pair in version:5.0.0 tag:v5.0.0; do
  field=${pair%%:*}; want=${pair#*:}; got=$(jq -r ".$field" /tmp/plan.json)
  [[ "$got" == "$want" ]] || { echo "::error::plan $field is $got, expected $want" >&2; fail=1; }
done
(( fail == 0 )) && echo "resume ok: a release that stopped before its tag goes straight on to build, tag and publish"

: > "$state/calls.jsonl"
rm -f /tmp/plan.json
out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  FAKE_ISSUES='[{"number": 12, "title": "x", "labels": [{"name": "Enhancement/major"}]}]' \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  FAKE_PR_LIST='[]' \
  FAKE_TAG_EXISTS=1 \
  FAKE_RELEASE_EXISTS=0 \
  GITHUB_OUTPUT="$work/output" \
  PATH="$work/bin:$PATH" \
  bash "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::a dispatch onto a tag with no release exited $status" >&2
  exit 1
fi

if jq -e -s 'any(.[]; .call == "pr create")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::opened a promotion for a version main already carries" >&2
  fail=1
fi
if jq -e -s 'any(.[]; .call == "version write")' "$state/calls.jsonl" >/dev/null; then
  echo "::error::wrote the version again on a release that is already tagged" >&2
  fail=1
fi
if [[ "$(jq -r '.version' /tmp/plan.json)" != "5.0.0" || "$(jq -r '.tag' /tmp/plan.json)" != "v5.0.0" ]]; then
  echo "::error::plan is not 5.0.0/v5.0.0" >&2
  fail=1
fi
(( fail == 0 )) && echo "tagged ok: a tag with no release resumes publishing instead of colliding"

printf 'widget.version=4.0.1\n' > "$state/main-gradle.properties"

label_issue() {
  printf '[{"number": 12, "title": "x", "labels": [{"name": "%s"}]}]' "$1"
}

bump_case() {
  local name=$1 issues=$2 want=$3 want_bump=$4
  rm -f /tmp/plan.json
  local out status got
  out=$(cd "$work" && env \
    REPO=acme/widget \
    DRY_RUN=true \
    GH_TOKEN=stub-default-token \
    APP_TOKEN=stub-app-token \
    FAKE_STATE="$state" \
    FAKE_ISSUES="$issues" \
    GITHUB_OUTPUT="$work/output" \
    PATH="$work/bin:$PATH" \
    bash "$prepare" 2>&1)
  status=$?
  if (( status != 0 )); then
    echo "::error::$name: the prepare step exited $status" >&2
    printf '%s\n' "$out" >&2
    return 1
  fi
  got=$(jq -r .version /tmp/plan.json 2>/dev/null || true)
  if [[ "$got" != "$want" ]]; then
    echo "::error::$name: planned $got, wanted $want" >&2
    printf '%s\n' "$out" >&2
    return 1
  fi
  got=$(jq -r .bump /tmp/plan.json 2>/dev/null || true)
  if [[ "$got" != "$want_bump" ]]; then
    echo "::error::$name: planned a $got, wanted a $want_bump (the plan says so too)" >&2
    return 1
  fi
  echo "ok $name plans $want"
}

refuse_case() {
  local name=$1 issues=$2 want=$3
  rm -f /tmp/plan.json
  local out status
  out=$(cd "$work" && env \
    REPO=acme/widget \
    DRY_RUN=true \
    GH_TOKEN=stub-default-token \
    APP_TOKEN=stub-app-token \
    FAKE_STATE="$state" \
    FAKE_ISSUES="$issues" \
    GITHUB_OUTPUT="$work/output" \
    PATH="$work/bin:$PATH" \
    bash "$prepare" 2>&1)
  status=$?
  if (( status == 0 )); then
    echo "::error::$name: the prepare step went ahead on a release it cannot number" >&2
    return 1
  fi
  if ! grep -qF "$want" <<<"$out"; then
    echo "::error::$name: the refusal did not say '$want'" >&2
    printf '%s\n' "$out" >&2
    return 1
  fi
  echo "ok $name refuses"
}

bump_case "a breaking enhancement" "$(label_issue 'Enhancement/major')" 5.0.0 major || fail=1
bump_case "a breaking fix" "$(label_issue 'Bug/major')" 5.0.0 major || fail=1
bump_case "a new API" "$(label_issue 'Enhancement/minor')" 4.1.0 minor || fail=1
bump_case "a bug fix" "$(label_issue 'Bug/minor')" 4.0.2 patch || fail=1
bump_case "a new API beside a bug fix" \
  '[{"number": 12, "title": "x", "labels": [{"name": "Bug/minor"}]},{"number": 13, "title": "y", "labels": [{"name": "Enhancement/minor"}]}]' \
  4.1.0 minor || fail=1
bump_case "a major beside a patch" \
  '[{"number": 12, "title": "x", "labels": [{"name": "Bug/minor"}]},{"number": 13, "title": "y", "labels": [{"name": "Enhancement/major"}]}]' \
  5.0.0 major || fail=1
refuse_case "an untagged issue" '[{"number": 12, "title": "x", "labels": [{"name": "bug"}]}]' '#12' || fail=1
refuse_case "no issue at all" '[]' 'no open issue is marked fixed-in-dev' || fail=1

refuse_case "a docs-only release" \
  '[{"number": 12, "title": "x", "labels": [{"name": "unaddressed"}], "body": "### Affected Minecraft versions\n\ndocs"}]' \
  'ships a change' || fail=1
bump_case "a docs issue beside a bug fix" \
  '[{"number": 12, "title": "x", "labels": [{"name": "unaddressed"}], "body": "### Affected Minecraft versions\n\ndocs"},{"number": 13, "title": "y", "labels": [{"name": "Bug/minor"}], "body": "### Affected Minecraft versions\n\n1.19.2"}]' \
  4.0.2 patch || fail=1

shipped=$(jq -c '[.issues[].number]' /tmp/plan.json 2>/dev/null || true)
if [[ "$shipped" != '[13]' ]]; then
  echo "::error::the plan carries $shipped as the shipped issues, expected [13]: a docs issue decides nothing" >&2
  fail=1
fi

if (( fail )); then
  exit 1
fi
echo "bump ok: the four labels decide patch, minor and major; an untagged release is refused"
