#!/usr/bin/env bash

AGING_MINUTES=45
AGING_GRANTS=3
LEASE_MINUTES=90
PICKUP_MINUTES=5

FORK_TIER=1
CHORE_NAME="Post-merge screenshot baselines"
UNVERSIONED="unversioned"


repo() {
  if [[ -n ${REPO:-} ]]; then
    printf '%s\n' "$REPO"
  else
    printf '%s\n' "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  fi
}

token() {
  printf '%s' "${GH_TOKEN:-${GITHUB_TOKEN:-}}"
}

now() {
  date +%s
}

iso() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ
}

parse_iso() {
  date -u -d "$1" +%s 2>/dev/null
}

log() {
  printf '[slot] %s\n' "$*" >&2
}

warn() {
  printf '::warning::%s\n' "$*" >&2
}

emit() {
  local path=${GITHUB_OUTPUT:-}
  if [[ -n $path ]]; then
    printf '%s=%s\n' "$1" "$2" >>"$path"
  fi
}

api_request() {
  local method=$1 path=$2 payload=${3-__NONE__} out errfile err
  errfile=$(mktemp)
  if [[ $payload == "__NONE__" ]]; then
    if out=$(GH_TOKEN="$(token)" gh api -X "$method" "$path" 2>"$errfile"); then
      rm -f "$errfile"
      printf '%s\n' "$out"
      return 0
    fi
  else
    if out=$(printf '%s' "$payload" | GH_TOKEN="$(token)" gh api -X "$method" "$path" --input - 2>"$errfile"); then
      rm -f "$errfile"
      printf '%s\n' "$out"
      return 0
    fi
  fi
  err=$(tr -s '\n' ' ' <"$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  API_ERROR=${err:-$out}
  API_ERROR=${API_ERROR//$'\n'/ }
  return 1
}


empty_state() {
  jq -n -c --arg mc "$1" '{mc: $mc, seq: 0, holder: null, entries: [], last_runs: {}}'
}

effective_tier() {
  local entry=$1 at=$2
  jq -r --argjson at "$at" --argjson am "$AGING_MINUTES" --argjson ag "$AGING_GRANTS" '
    (.tier // 0) as $t |
    if $t <= 0 then $t
    elif (((($at - ((.enqueued_at // "1970-01-01T00:00:00Z") | fromdateiso8601)) / 60) >= $am)
          or ((.overtaken // 0) >= $ag)) then 0
    else $t end
  ' <<<"$entry"
}

ordered_entries() {
  local state=$1 at=$2
  jq -c --argjson at "$at" --argjson am "$AGING_MINUTES" --argjson ag "$AGING_GRANTS" '
    def tier:
      (.tier // 0) as $t |
      if $t <= 0 then $t
      elif (((($at - ((.enqueued_at // "1970-01-01T00:00:00Z") | fromdateiso8601)) / 60) >= $am)
            or ((.overtaken // 0) >= $ag)) then 0
      else $t end;
    (.entries // []) | sort_by([tier, (.seq // 0)])
  ' <<<"$state"
}

line_of() {
  local head=${1%%/*}
  if [[ $head =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    printf '%s\n' "$head"
  else
    printf '%s\n' "$UNVERSIONED"
  fi
}


line_init() {
  local mc=$1 slug
  LINE_MC=$mc
  LINE_BRANCH="ci-queue/$mc"
  slug=$(printf '%s' "$mc" | sed -E 's/[^a-z0-9]+/-/g')
  LINE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/slot-$slug-XXXXXX")
}

line_ensure() {
  [[ -d $LINE_DIR/.git ]] && return 0
  git -C "$LINE_DIR" init -q
  git -C "$LINE_DIR" remote add origin "https://x-access-token:$(token)@github.com/$(repo).git"
  git -C "$LINE_DIR" config user.name 'ci-pipeline-commits[bot]'
  git -C "$LINE_DIR" config user.email 'ci-pipeline-commits[bot]@users.noreply.github.com'
}

line_git() {
  git -C "$LINE_DIR" "$@"
}

line_read() {
  local mc=$1 blob
  line_init "$mc"
  line_ensure
  if ! line_git fetch -q --depth=1 origin "$LINE_BRANCH" >/dev/null 2>&1; then
    LINE_STATE=$(empty_state "$mc")
    LINE_PARENT=""
    return 0
  fi
  LINE_PARENT=$(line_git rev-parse FETCH_HEAD | tr -d '\n')
  if blob=$(line_git show 'FETCH_HEAD:queue.json' 2>/dev/null); then
    LINE_STATE=$blob
  else
    LINE_STATE=$(empty_state "$mc")
  fi
}

line_update() {
  local mc=$1 callback=$2
  shift 2
  local attempt state parent new tree commit
  local -a commit_args
  for (( attempt = 1; attempt <= 6; attempt++ )); do
    line_read "$mc"
    state=$LINE_STATE
    parent=$LINE_PARENT
    NEW_STATE=""
    "$callback" "$state" "$@"
    new=$NEW_STATE
    if [[ -z $new ]]; then
      LINE_STATE=$state
      return 0
    fi
    if [[ -n $parent ]]; then
      line_git reset -q --hard "$parent" >/dev/null 2>&1 || true
    else
      line_git rm -q --cached --ignore-unmatch queue.json >/dev/null 2>&1 || true
      rm -f "$LINE_DIR/queue.json"
    fi
    printf '%s' "$new" | jq -S --indent 2 '.' >"$LINE_DIR/queue.json"
    line_git add queue.json >/dev/null 2>&1 || { warn "could not stage queue.json"; return 1; }
    tree=$(line_git write-tree) || { warn "could not write the queue tree"; return 1; }
    commit_args=(commit-tree "$tree" -m "slot($mc): update")
    if [[ -n $parent ]]; then
      commit_args+=(-p "$parent")
    fi
    commit=$(line_git "${commit_args[@]}") || { warn "could not commit the queue update"; return 1; }
    if line_git push -q origin "$commit:refs/heads/$LINE_BRANCH" >/dev/null 2>&1; then
      LINE_STATE=$new
      return 0
    fi
    log "$LINE_BRANCH moved under us; retrying"
    sleep 1
  done
  echo "::error::could not write $LINE_BRANCH after 6 attempts" >&2
  return 1
}

known_lines() {
  local url row ref
  url="https://x-access-token:$(token)@github.com/$(repo).git"
  while IFS= read -r row; do
    [[ -n $row ]] || continue
    ref=${row#*$'\t'}
    printf '%s\n' "${ref#refs/heads/ci-queue/}"
  done < <(git ls-remote --heads "$url" 'refs/heads/ci-queue/*' 2>/dev/null || true) | LC_ALL=C sort -u
}


pr_info() {
  local number=$1 out errfile
  errfile=$(mktemp)
  if out=$(GH_TOKEN="$(token)" gh api "repos/$(repo)/pulls/$number" \
    --jq '{state, sha: .head.sha, draft, repo: .head.repo.full_name}' 2>"$errfile"); then
    rm -f "$errfile"
    printf '%s\n' "$out"
    return 0
  fi
  rm -f "$errfile"
  return 1
}

run_alive() {
  local sha=$1 body
  if ! body=$(api_request GET "repos/$(repo)/actions/runs?head_sha=$sha&per_page=50"); then
    warn "could not list the runs for ${sha:0:7}: $API_ERROR"
    return 0
  fi
  jq -e '(.workflow_runs // []) |
    any(.status == "queued" or .status == "in_progress" or .status == "waiting" or
        .status == "pending" or .status == "requested")' <<<"$body" >/dev/null
}

put_check() {
  local sha=$1 status=$2 conclusion=$3 title=$4 summary=$5
  local existing payload errfile err
  [[ -n $sha ]] || return 0
  existing=$(GH_TOKEN="$(token)" gh api "repos/$(repo)/commits/$sha/check-runs?check_name=Test%20queue" \
    --jq '.check_runs[0].id // empty' 2>/dev/null) || existing=""
  payload=$(jq -n -c --arg name "Test queue" --arg sha "$sha" --arg status "$status" \
    --arg title "$title" --arg summary "$summary" --arg conclusion "$conclusion" '
    {name: $name, head_sha: $sha, status: $status,
     output: {title: $title, summary: $summary}}
    + (if $conclusion != "" then {conclusion: $conclusion} else {} end)')
  errfile=$(mktemp)
  if [[ -n $existing ]]; then
    api_request PATCH "repos/$(repo)/check-runs/$existing" "$payload" >/dev/null 2>"$errfile"
  else
    api_request POST "repos/$(repo)/check-runs" "$payload" >/dev/null 2>"$errfile"
  fi
  local rc=$?
  if (( rc != 0 )); then
    err=$(tr -s '\n' ' ' <"$errfile" 2>/dev/null || true)
    warn "could not report the Test queue check on ${sha:0:7}: ${err:-$API_ERROR}"
  fi
  rm -f "$errfile"
}

holder_moved() {
  local holder=$1 pr sha info
  jq -e '(.kind // "") == "pr" and ((.pr // "") != "")' <<<"$holder" >/dev/null || return 1
  pr=$(jq -r '.pr' <<<"$holder")
  sha=$(jq -r '.sha // ""' <<<"$holder")
  info=$(pr_info "$pr") || return 1
  [[ $(jq -r '.state // ""' <<<"$info") != open ]] && return 0
  [[ $(jq -r '.sha // ""' <<<"$info") != "$sha" ]]
}

cancel_stale() {
  local sha=$1 why=$2 body id event status name verb errfile err
  [[ -n $sha ]] || return 0
  if ! body=$(api_request GET "repos/$(repo)/actions/runs?head_sha=$sha&per_page=50"); then
    warn "could not list the runs of ${sha:0:7}: $API_ERROR"
    return 0
  fi
  while IFS=$'\t' read -r id event status name; do
    [[ -n $id ]] || continue
    case $event in
      pull_request | pull_request_target) ;;
      *) continue ;;
    esac
    case $status in
      queued | waiting | pending | requested) verb=force-cancel ;;
      in_progress) verb=cancel ;;
      *) continue ;;
    esac
    errfile=$(mktemp)
    if GH_TOKEN="$(token)" gh api -X POST "repos/$(repo)/actions/runs/$id/$verb" >/dev/null 2>"$errfile"; then
      log "cancelled run $id ($name) of ${sha:0:7}: $why"
    else
      err=$(tr -s '\n' ' ' <"$errfile" 2>/dev/null || true)
      warn "could not cancel run $id of ${sha:0:7}: $err"
    fi
    rm -f "$errfile"
  done < <(jq -r '(.workflow_runs // [])[] | [.id, (.event // ""), (.status // ""), (.name // "")] | @tsv' <<<"$body")
}


prune_state() {
  local state=$1 force=$2 changed=0 holder kind pr sha lease_str lease_until granted granted_at
  holder=$(jq -c '.holder' <<<"$state")
  if [[ -n $holder && $holder != null ]]; then
    kind=$(jq -r '.kind // ""' <<<"$holder")
    pr=$(jq -r '.pr // ""' <<<"$holder")
    sha=$(jq -r '.sha // ""' <<<"$holder")
    lease_str=$(jq -r '.lease_until // ""' <<<"$holder")
    lease_until=$(parse_iso "$lease_str" || echo 0)
    granted_at=$(jq -r '.granted_at // ""' <<<"$holder")
    if [[ -n $granted_at ]]; then
      granted=$(parse_iso "$granted_at")
    else
      granted=$(( lease_until - LEASE_MINUTES * 60 ))
    fi
    local abandoned=0
    if [[ -n $sha ]] && (( $(now) - granted > PICKUP_MINUTES * 60 )); then
      if ! run_alive "$sha"; then
        abandoned=1
      fi
    fi
    if [[ $force == true ]]; then
      log "force-clearing the holder ($kind)"
      changed=1
    elif (( lease_until <= $(now) )); then
      log "the holder's lease expired at $lease_str"
      changed=1
    elif holder_moved "$holder"; then
      log "the $kind grant of ${sha:0:7} is superseded: PR #$pr moved on, so nothing will release it"
      cancel_stale "$sha" "PR #$pr moved on"
      changed=1
    elif (( abandoned )); then
      log "the $kind grant of ${sha:0:7} is orphaned: no run of that commit is queued or running, so nothing will release it before $lease_str"
      changed=1
    fi
    if (( changed )); then
      state=$(jq -c '.holder = null' <<<"$state")
    fi
  fi

  local keep='[]' entry esha target seq info estate isha
  declare -A seen_chore=()
  while IFS= read -r entry; do
    [[ -n $entry && $entry != null ]] || continue
    kind=$(jq -r '.kind // ""' <<<"$entry")
    if [[ $kind == pr ]]; then
      pr=$(jq -r '.pr // ""' <<<"$entry")
      esha=$(jq -r '.sha // ""' <<<"$entry")
      if info=$(pr_info "$pr"); then
        estate=$(jq -r '.state // ""' <<<"$info")
        isha=$(jq -r '.sha // ""' <<<"$info")
        if [[ $estate != open || $isha != "$esha" ]]; then
          log "dropping PR #$pr: closed, merged, or its head moved"
          cancel_stale "$esha" "PR #$pr moved on"
          changed=1
          continue
        fi
      else
        log "dropping PR #$pr: closed, merged, or its head moved"
        changed=1
        continue
      fi
      keep=$(jq -c --argjson e "$entry" '. + [$e]' <<<"$keep")
    elif [[ $kind == chore ]]; then
      esha=$(jq -r '.sha // ""' <<<"$entry")
      target=$(jq -r '.target // ""' <<<"$entry")
      seq=$(jq -r '.seq // 0' <<<"$entry")
      holder=$(jq -c '.holder' <<<"$state")
      if [[ -n $holder && $holder != null ]] &&
        [[ $(jq -r '.kind // ""' <<<"$holder") == chore && $(jq -r '.sha // ""' <<<"$holder") == "$esha" ]]; then
        log "dropping chore ${esha:0:7}: it already holds the slot"
        changed=1
        continue
      fi
      if [[ -n ${seen_chore[$target]+x} ]] && (( ${seen_chore[$target]} > seq )); then
        changed=1
        continue
      fi
      seen_chore[$target]=$seq
      keep=$(jq -c --argjson e "$entry" '. + [$e]' <<<"$keep")
    else
      keep=$(jq -c --argjson e "$entry" '. + [$e]' <<<"$keep")
    fi
  done < <(jq -c '.entries // [] | .[]' <<<"$state")
  state=$(jq -c --argjson keep "$keep" '.entries = $keep' <<<"$state")
  PRUNED_STATE=$state
  PRUNE_CHANGED=$changed
}

report_positions() {
  local state=$1 at
  at=$(now)
  local sha pos total ahead
  while IFS=$'\t' read -r sha pos total ahead; do
    [[ -n $sha ]] || continue
    local word=entries
    (( ahead == 1 )) && word=entry
    put_check "$sha" queued "" "queued: position $pos of $total" \
      "$ahead fork $word ahead. The matrix starts when this version line's slot is free."
  done < <(jq -r --argjson at "$at" --argjson am "$AGING_MINUTES" --argjson ag "$AGING_GRANTS" '
    def tier:
      (.tier // 0) as $t |
      if $t <= 0 then $t
      elif (((($at - ((.enqueued_at // "1970-01-01T00:00:00Z") | fromdateiso8601)) / 60) >= $am)
            or ((.overtaken // 0) >= $ag)) then 0
      else $t end;
    (.entries // []) | sort_by([tier, (.seq // 0)]) as $q |
    ($q | to_entries) | .[] |
    . as $item |
    ([$q[0:$item.key][] | select(tier > ($q[$item.key] | tier))] | length) as $ahead |
    [($item.value.sha // ""), ($item.key + 1), ($q | length), $ahead] | @tsv
  ' <<<"$state")
}

reconcile_decide() {
  local state=$1 force=$2
  prune_state "$state" "$force"
  local st=$PRUNED_STATE changed=$PRUNE_CHANGED holder
  holder=$(jq -c '.holder' <<<"$st")
  if [[ $holder == null ]]; then
    local queue entry eid kind pr sha fork entries now_s holder_new
    queue=$(ordered_entries "$st" "$(now)")
    if (( $(jq 'length' <<<"$queue") > 0 )); then
      entry=$(jq -c '.[0]' <<<"$queue")
      eid=$(jq -r '.id' <<<"$entry")
      kind=$(jq -r '.kind // ""' <<<"$entry")
      pr=$(jq -r '.pr // ""' <<<"$entry")
      sha=$(jq -r '.sha // ""' <<<"$entry")
      fork=$(jq -r '.fork // false' <<<"$entry")
      entries=$(jq -c --arg id "$eid" '[.entries[]? | select(.id != $id)]' <<<"$st")
      if [[ $fork != true ]]; then
        entries=$(jq -c '[.[] | if .fork == true then .overtaken = ((.overtaken // 0) + 1) else . end]' <<<"$entries")
      fi
      now_s=$(now)
      holder_new=$(jq -n -c --arg id "$eid" --arg kind "$kind" --arg pr "$pr" --arg sha "$sha" \
        --arg granted "$(iso "$now_s")" --arg lease "$(iso $(( now_s + LEASE_MINUTES * 60 )))" '
        {id: $id, kind: $kind, pr: $pr, sha: $sha, granted_at: $granted, lease_until: $lease}')
      st=$(jq -c --argjson entries "$entries" --argjson holder "$holder_new" \
        '.entries = $entries | .holder = $holder' <<<"$st")
      if [[ -n $pr ]]; then
        log "granted $RECONCILE_MC to $kind $pr"
      else
        log "granted $RECONCILE_MC to $kind ${sha:0:7}"
      fi
      changed=1
    fi
  fi
  if (( changed )); then
    NEW_STATE=$st
  else
    NEW_STATE=""
  fi
}

reconcile() {
  local mc=$1 force=${2:-false}
  RECONCILE_MC=$mc
  line_update "$mc" reconcile_decide "$force" || return 1
  report_positions "$LINE_STATE"
}

enqueue_decide() {
  local state=$1 kind=$2 spec=$3
  local before after cleaned holder_same seq tier now_iso entry
  before=$(jq -cS '.' <<<"$state")
  now_iso=$(iso "$(now)")
  cleaned=$(jq -c --arg kind "$kind" --argjson spec "$spec" '
    [.entries[]? | select(
      if .kind != $kind then true
      elif $kind == "pr" then ((.pr // "") | tostring) != (($spec.pr // "") | tostring)
      else .sha != ($spec.sha // null) end)]' <<<"$state")
  holder_same=$(jq -r --arg kind "$kind" --argjson spec "$spec" '
    (.holder // {}) as $h |
    if ($h.kind // "") != $kind then false
    elif $kind == "pr" then (($h.pr // "") | tostring) == (($spec.pr // "") | tostring)
    else ($h.sha // null) == ($spec.sha // null) end' <<<"$state")
  if [[ $holder_same == true ]]; then
    after=$(jq -cS --argjson entries "$cleaned" '.entries = $entries' <<<"$state")
  else
    seq=$(jq -r '.seq // 0' <<<"$state")
    seq=$(( seq + 1 ))
    case $kind in
      chore | release) tier=-1 ;;
      *) if [[ $(jq -r '.fork // false' <<<"$spec") == true ]]; then tier=$FORK_TIER; else tier=0; fi ;;
    esac
    entry=$(jq -n -c --argjson seq "$seq" --arg kind "$kind" --argjson spec "$spec" \
      --argjson tier "$tier" --arg enq "$now_iso" '
      {id: ("e-" + ($seq | tostring)), kind: $kind,
       pr: ($spec.pr // ""), sha: ($spec.sha // ""),
       head_repo: ($spec.head_repo // ""), fork: ($spec.fork // false),
       target: ($spec.target // ""), compare: ($spec.compare // ""),
       tier: $tier, seq: $seq, overtaken: 0, enqueued_at: $enq}')
    after=$(jq -cS --argjson entries "$cleaned" --argjson seq "$seq" --argjson entry "$entry" \
      '.entries = $entries + [$entry] | .seq = $seq' <<<"$state")
  fi
  if [[ $after == "$before" ]]; then
    NEW_STATE=""
  else
    NEW_STATE=$after
  fi
}

enqueue() {
  local kind=$1 mc=$2 spec=$3 pr sha
  line_update "$mc" enqueue_decide "$kind" "$spec" || return 1
  pr=$(jq -r '.pr // ""' <<<"$spec")
  sha=$(jq -r '.sha // ""' <<<"$spec")
  if [[ -n $pr ]]; then
    log "queued $kind $pr on $mc"
  else
    log "queued $kind ${sha:0:7} on $mc"
  fi
}

drop_pr_decide() {
  local state=$1 number=$2 keep before after
  before=$(jq -cS '.' <<<"$state")
  keep=$(jq -c --arg number "$number" '
    [.entries[]? | select(.kind != "pr" or ((.pr // "") | tostring) != $number)]' <<<"$state")
  after=$(jq -cS --argjson keep "$keep" '.entries = $keep' <<<"$state")
  if [[ $after == "$before" ]]; then
    NEW_STATE=""
  else
    NEW_STATE=$after
  fi
}

drop_pr() {
  local mc=$1 number=$2
  line_update "$mc" drop_pr_decide "$number"
}

holds() {
  local mc=$1 pr=$2 sha=$3 holder
  line_read "$mc"
  holder=$(jq -c '.holder // {}' <<<"$LINE_STATE")
  if [[ -n $pr && $(jq -r '.pr // ""' <<<"$holder") != "$pr" ]]; then
    return 1
  fi
  [[ $(jq -r '.sha // ""' <<<"$holder") == "$sha" ]]
}

release_decide() {
  local state=$1 pr=$2 sha=$3 holder hpr hsha
  holder=$(jq -c '.holder // {}' <<<"$state")
  hpr=$(jq -r '.pr // ""' <<<"$holder")
  hsha=$(jq -r '.sha // ""' <<<"$holder")
  if [[ -n $pr && $hpr != "$pr" ]] || [[ $hsha != "$sha" ]]; then
    NEW_STATE=""
    return 0
  fi
  if [[ -n $pr ]]; then
    NEW_STATE=$(jq -c --arg pr "$pr" --arg sha "$sha" --arg at "$(iso "$(now)")" '
      .holder = null | .last_runs = ((.last_runs // {}) + {($pr): {sha: $sha, at: $at}})' <<<"$state")
  else
    NEW_STATE=$(jq -c '.holder = null' <<<"$state")
  fi
}

release() {
  local mc=$1 pr=$2 sha=$3
  line_update "$mc" release_decide "$pr" "$sha" || return 1
  put_check "$sha" completed success released "$mc slot released"
  if [[ -n $pr ]]; then
    log "$mc: released by PR #$pr"
  else
    log "$mc: released the chore slot for ${sha:0:7}"
  fi
  reconcile "$mc"
}

take() {
  local mc=$1 kind=$2 spec=$3 minutes=$4
  local pr sha deadline
  pr=$(jq -r '.pr // ""' <<<"$spec")
  sha=$(jq -r '.sha // ""' <<<"$spec")
  enqueue "$kind" "$mc" "$spec" || return 1
  deadline=$(( $(date +%s) + minutes * 60 ))
  while true; do
    reconcile "$mc" || return 1
    if holds "$mc" "$pr" "$sha"; then
      if [[ -n $pr ]]; then
        put_check "$sha" in_progress "" running "the $mc slot is running this pull request."
        log "$mc: PR #$pr now holds the slot"
      else
        put_check "$sha" in_progress "" running "the $mc slot is running this chore."
        log "$mc: chore ${sha:0:7} now holds the slot"
      fi
      return 0
    fi
    line_read "$mc"
    local queue position holder kind_of
    queue=$(ordered_entries "$LINE_STATE" "$(now)")
    position=$(jq -r --arg pr "$pr" --arg sha "$sha" '
      to_entries | map(select(
        if $pr != "" then ((.value.pr // "") | tostring) == $pr
        else ((.value.pr // "") == "") and (.value.sha // "") == $sha end)) |
      if length > 0 then (.[0].key + 1 | tostring) else "" end' <<<"$queue")
    if [[ -z $position ]]; then
      enqueue "$kind" "$mc" "$spec" || return 1
    fi
    holder=$(jq -c '.holder // {}' <<<"$LINE_STATE")
    kind_of=$(jq -r '.kind // ""' <<<"$holder")
    if [[ -n $position ]]; then
      log "$mc: waiting at position $position; slot held by ${kind_of:-nobody}"
    else
      log "$mc: waiting (not in the queue); slot held by ${kind_of:-nobody}"
    fi
    if (( $(date +%s) >= deadline )); then
      if [[ -n $pr ]]; then
        warn "$mc: PR #$pr was still queued after $minutes minutes"
      else
        warn "$mc: chore ${sha:0:7} was still queued after $minutes minutes"
      fi
      return 1
    fi
    sleep 20
  done
}


on_pull_request() {
  local payload=$1 action pr target mc
  action=$(jq -r '.action // ""' <<<"$payload")
  pr=$(jq -r '.pull_request.number' <<<"$payload")
  target=$(jq -r '.pull_request.base.ref' <<<"$payload")
  mc=$(line_of "$target")
  if [[ $action == closed ]]; then
    drop_pr "$mc" "$pr"
  fi
  reconcile "$mc"
}

on_push() {
  local payload=$1 ref message pusher mc sha
  ref=$(jq -r '.ref' <<<"$payload")
  ref=${ref#refs/heads/}
  [[ $ref == */development ]] || return 0
  message=$(jq -r '((.head_commit // {}).message // "") | split("\n")[0]' <<<"$payload")
  if [[ $message == "chore: sync screenshot baselines"* ]]; then
    log "this push is the chore's own; not queueing it"
    return 0
  fi
  pusher=$(jq -r '((.pusher // {}).name // (.sender // {}).login // "")' <<<"$payload")
  if [[ $pusher =~ \[bot\]$ ]]; then
    log "pushed by $pusher, which the chore skips; not queueing it"
    return 0
  fi
  mc=$(line_of "$ref")
  sha=$(jq -r '.after' <<<"$payload")
  enqueue chore "$mc" "$(jq -n -c --arg sha "$sha" --arg target "$ref" \
    '{pr: "", sha: $sha, target: $target, compare: "", fork: false, head_repo: ""}')" || return 1
  reconcile "$mc"
}

hold() {
  local mc=$1 kind=$2 pr=$3
  line_update "$mc" hold_decide "$kind" "$pr" || return 1
  if [[ -n $pr ]]; then
    log "$mc: held for $kind $pr"
  else
    log "$mc: held for $kind"
  fi
}

hold_decide() {
  local state=$1 kind=$2 pr=$3 now_s
  now_s=$(now)
  NEW_STATE=$(jq -c --arg id "h-$now_s" --arg kind "$kind" --arg pr "$pr" \
    --arg lease "$(iso $(( now_s + 120 * 60 )))" '
    .holder = {id: $id, kind: $kind, pr: $pr, sha: "", lease_until: $lease}' <<<"$state")
}

free_decide() {
  local state=$1
  if [[ $(jq -c '.holder' <<<"$state") == null ]]; then
    NEW_STATE=""
    return 0
  fi
  NEW_STATE=$(jq -c '.holder = null' <<<"$state")
}

free() {
  local mc=$1 holder kind
  line_read "$mc"
  holder=$(jq -c '.holder' <<<"$LINE_STATE")
  if [[ -z $holder || $holder == null ]]; then
    log "$mc: nothing to free"
    reconcile "$mc"
    return 0
  fi
  kind=$(jq -r '.kind // ""' <<<"$holder")
  line_update "$mc" free_decide || return 1
  log "$mc: freed the $kind holder"
  reconcile "$mc"
}


flag_value() {
  local name=$1 value=${2-}
  if [[ -z $value || $value == --* ]]; then
    echo "argument $name: expected one argument" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

main() {
  local command=${1-}
  if (( $# > 0 )); then shift; fi

  case $command in
    event)
      local event=${GITHUB_EVENT_NAME:-} payload force=false
      payload=$(cat "${GITHUB_EVENT_PATH:?GITHUB_EVENT_PATH is not set}")
      if [[ ${FORCE:-} == true || ${FORCE:-} == TRUE || ${FORCE:-} == True ]]; then
        force=true
      fi
      case $event in
        pull_request_target) on_pull_request "$payload" ;;
        push) on_push "$payload" ;;
        *)
          local line
          while IFS= read -r line; do
            [[ -n $line ]] || continue
            reconcile "$line" "$force"
          done < <(known_lines)
          ;;
      esac
      ;;

    reconcile)
      local mc="" force=false
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          --force) force=true; shift ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      if [[ -n $mc ]]; then
        reconcile "$mc" "$force"
      else
        local line
        while IFS= read -r line; do
          [[ -n $line ]] || continue
          reconcile "$line" "$force"
        done < <(known_lines)
      fi
      ;;

    take)
      local mc="" kind=pr pr="" sha="" target="" compare="" fork="false" head_repo="" minutes=90
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          --kind) kind=$(flag_value --kind "${2-}") || return 1; shift 2 ;;
          --pr) pr=$(flag_value --pr "${2-}") || return 1; shift 2 ;;
          --sha) sha=$(flag_value --sha "${2-}") || return 1; shift 2 ;;
          --target) target=$(flag_value --target "${2-}") || return 1; shift 2 ;;
          --compare) compare=$(flag_value --compare "${2-}") || return 1; shift 2 ;;
          --fork) fork=$(flag_value --fork "${2-}") || return 1; shift 2 ;;
          --head-repo) head_repo=$(flag_value --head-repo "${2-}") || return 1; shift 2 ;;
          --minutes) minutes=$(flag_value --minutes "${2-}") || return 1; shift 2 ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      case $kind in
        pr | chore | release) ;;
        *) echo "invalid choice: '$kind' (choose from 'chore', 'pr', 'release')" >&2; return 2 ;;
      esac
      if [[ $kind == pr ]]; then
        [[ -n $pr ]] || { echo "the following arguments are required: --pr" >&2; return 2; }
      fi
      [[ -n $sha ]] || { echo "the following arguments are required: --sha" >&2; return 2; }
      if [[ -z $mc ]]; then
        mc=$(line_of "$target")
      fi
      emit mc "$mc"
      take "$mc" "$kind" "$(jq -n -c --arg pr "$pr" --arg sha "$sha" --arg target "$target" \
        --arg compare "$compare" --arg fork "$fork" --arg head_repo "$head_repo" '
        {pr: $pr, sha: $sha, target: $target, compare: $compare,
         fork: ($fork == "true"), head_repo: $head_repo}')" "$minutes"
      ;;

    release)
      local mc="" pr="" sha="" target=""
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          --pr) pr=$(flag_value --pr "${2-}") || return 1; shift 2 ;;
          --sha) sha=$(flag_value --sha "${2-}") || return 1; shift 2 ;;
          --target) target=$(flag_value --target "${2-}") || return 1; shift 2 ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      if [[ -z $pr && -z $sha ]]; then
        echo "the following arguments are required: --pr or --sha" >&2
        return 2
      fi
      if [[ -z $mc ]]; then
        mc=$(line_of "$target")
      fi
      emit mc "$mc"
      release "$mc" "$pr" "$sha"
      ;;

    status)
      local mc=""
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      if [[ -n $mc ]]; then
        line_read "$mc"
        jq --arg mc "$mc" '. + {mc: $mc}' <<<"$LINE_STATE" | jq -S --indent 2 '.'
      else
        local line
        while IFS= read -r line; do
          [[ -n $line ]] || continue
          line_read "$line"
          jq --arg mc "$line" '. + {mc: $mc}' <<<"$LINE_STATE" | jq -S --indent 2 '.'
        done < <(known_lines)
      fi
      ;;

    hold)
      local mc="" pr=""
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          --pr) pr=$(flag_value --pr "${2-}") || return 1; shift 2 ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      [[ -n $mc ]] || { echo "the following arguments are required: --mc" >&2; return 2; }
      hold "$mc" release "$pr"
      ;;

    free)
      local mc=""
      while (( $# > 0 )); do
        case $1 in
          --mc) mc=$(flag_value --mc "${2-}") || return 1; shift 2 ;;
          *) echo "unknown argument: $1" >&2; return 1 ;;
        esac
      done
      [[ -n $mc ]] || { echo "the following arguments are required: --mc" >&2; return 2; }
      free "$mc"
      ;;

    *)
      echo "the following arguments are required: command" >&2
      return 2
      ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  set -uo pipefail
  main "$@"
fi
