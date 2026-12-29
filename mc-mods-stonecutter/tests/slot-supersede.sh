#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
name=$(basename "$root")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/state"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
printf '%s\n' "$args" >> "$FAKE_GH_DIR/calls"
case "$args" in
  *"/pulls/"*)
    if [[ -f "$FAKE_GH_DIR/pr-fails" ]]; then
      echo "gh: API rate limit exceeded" >&2
      exit 1
    fi
    cat "$FAKE_GH_DIR/pr.json"
    ;;
  *"actions/runs?head_sha="*)
    cat "$FAKE_GH_DIR/runs.json"
    ;;
  *)
    printf '{}\n'
    ;;
esac
STUB
chmod +x "$work/bin/gh"

status=0
module="$root/../mc-mods-stonecutter/types/slot/run/slot.sh"
if [[ ! -f "$module" ]]; then
  echo "::error::$name: no slot implementation at $module"
  exit 1
fi

env \
  REPO=acme/widget \
  GH_TOKEN=stub \
  FAKE_GH_DIR="$work/state" \
  PATH="$work/bin:$PATH" \
  bash -s -- "$module" "$work/state" <<'TEST' || status=1
set -uo pipefail
module=$1
state_dir=$2

source "$module"

calls_file="$state_dir/calls"
problems=()

runs_json='{"workflow_runs": [
  {"id": 101, "name": "PR validation", "event": "pull_request_target", "status": "queued"},
  {"id": 102, "name": "Shared CI", "event": "pull_request", "status": "in_progress"},
  {"id": 103, "name": "Post-merge screenshot baselines", "event": "workflow_run", "status": "queued"},
  {"id": 104, "name": "Node suites", "event": "pull_request", "status": "completed"}
]}'

reset() {
  local pr_json=$1 pr_fails=${2:-0}
  : > "$calls_file"
  printf '%s\n' "$runs_json" > "$state_dir/runs.json"
  rm -f "$state_dir/pr.json" "$state_dir/pr-fails"
  if [[ -n $pr_json ]]; then
    printf '%s\n' "$pr_json" > "$state_dir/pr.json"
  fi
  if (( pr_fails )); then
    : > "$state_dir/pr-fails"
  fi
}

calls() {
  grep -v '^$' "$calls_file" || true
}

grant() {
  local sha=$1 pr=${2:-422}
  jq -n -c --arg sha "$sha" --arg pr "$pr" \
    --arg granted "$(iso $(( $(now) - 60 )))" \
    --arg lease "$(iso $(( $(now) + 89 * 60 )))" '
    {id: "e-3", kind: "pr", pr: $pr, sha: $sha, granted_at: $granted, lease_until: $lease}'
}

entry() {
  local sha=$1 pr=${2:-422}
  jq -n -c --arg sha "$sha" --arg pr "$pr" '
    {id: "e-4", kind: "pr", pr: $pr, sha: $sha, tier: 0, seq: 4, overtaken: 0,
     enqueued_at: "2026-12-09T15:37:54Z"}'
}

queue_json() {
  local holder=${1:-null} entries=${2:-[]}
  jq -n -c --argjson holder "$holder" --argjson entries "$entries" '
    {mc: "unversioned", seq: 5, holder: $holder, entries: $entries, last_runs: {}}'
}

sha_a=$(printf 'a%.0s' {1..40})
sha_b=$(printf 'b%.0s' {1..40})

reset "$(jq -n -c --arg sha "$sha_b" '{state: "open", sha: $sha}')"
prune_state "$(queue_json "$(grant "$sha_a")")" false
if [[ $(jq -r '.holder' <<<"$PRUNED_STATE") != null ]]; then
  problems+=("a holder whose pull request moved on kept the slot")
fi
verb_of=""
for run_id in 101 102 103 104; do
  for call in $(calls); do
    if [[ $call == *"/actions/runs/$run_id/"* ]]; then
      verb=${call##*/}
      case $run_id in
        101) verb_of="$verb_of 101:$verb" ;;
        102) verb_of="$verb_of 102:$verb" ;;
        103) verb_of="$verb_of 103:$verb" ;;
        104) verb_of="$verb_of 104:$verb" ;;
      esac
    fi
  done
done
[[ $verb_of == *"101:force-cancel"* ]] || problems+=("the queued superseded run was not force-cancelled (calls:$verb_of)")
[[ $verb_of == *"102:cancel"* ]] || problems+=("the running superseded run was not cancelled (calls:$verb_of)")
[[ $verb_of == *"103:"* ]] && problems+=("the post-merge chore's run was cancelled: a push's chore is not superseded work")
[[ $verb_of == *"104:"* ]] && problems+=("a completed run was cancelled")

reset "$(jq -n -c --arg sha "$sha_a" '{state: "open", sha: $sha}')"
prune_state "$(queue_json "$(grant "$sha_a")")" false
if [[ $(jq -r '.holder' <<<"$PRUNED_STATE") == null ]]; then
  problems+=("a live holder was reclaimed")
fi
cancels=$(calls | grep '/actions/runs/' || true)
if [[ -n $cancels ]]; then
  problems+=("a live holder's grant cancelled runs: $cancels")
fi

reset "" 1
prune_state "$(queue_json "$(grant "$sha_a")")" false
if [[ $(jq -r '.holder' <<<"$PRUNED_STATE") == null ]]; then
  problems+=("a holder was reclaimed on a failed pull request lookup")
fi
cancels=$(calls | grep '/actions/runs/' || true)
if [[ -n $cancels ]]; then
  problems+=("a failed lookup still cancelled runs: $cancels")
fi

reset "$(jq -n -c --arg sha "$sha_b" '{state: "open", sha: $sha}')"
prune_state "$(queue_json null "[$(entry "$sha_a")]")" false
if [[ $(jq 'length' <<<"$(jq '.entries' <<<"$PRUNED_STATE")") != 0 ]]; then
  problems+=("a queued entry whose pull request moved on was kept")
fi
if ! calls | grep -q '/force-cancel'; then
  problems+=("a dropped entry's queued runs were not cancelled (calls: $(calls | tr '\n' ' '))")
fi

reset "$(jq -n -c --arg sha "$sha_a" '{state: "closed", sha: $sha}')"
prune_state "$(queue_json "$(grant "$sha_a")")" false
if [[ $(jq -r '.holder' <<<"$PRUNED_STATE") != null ]]; then
  problems+=("a holder whose pull request closed kept the slot")
fi

if (( ${#problems[@]} > 0 )); then
  for problem in "${problems[@]}"; do
    echo "::error::$module: $problem"
  done
  exit 1
fi
echo "$(dirname "$module"): slot supersede ok"
TEST

(( status == 0 )) || exit 1
echo "slot supersede ok"
