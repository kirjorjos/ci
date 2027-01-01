#!/usr/bin/env bash

set -uo pipefail

MAX_DEPTH=5
PULL_REQUEST_TARGET_TYPES=("rules")

problems=()
warnings=()
summary=()
WORKFLOW_PATHS=()
declare -A WORKFLOWS=()
UNRESOLVED=()
CONTEXTS=()

die() {
  echo "$1" >&2
  exit 1
}


gh_raw() {
  local path=$1 out
  if ! out=$(gh api -H "Accept: application/vnd.github.raw" "$path" 2>&1); then
    echo "gh api $path failed: $out" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

api_json() {
  local path=$1 out
  if ! out=$(gh api "$path" 2>&1); then
    echo "gh api $path failed: $out" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

external_fetcher() {
  local uses=$1 repo path ref
  [[ $uses =~ ^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/(\.github/workflows/[A-Za-z0-9_./-]+\.ya?ml)@(.+)$ ]] || return 1
  repo=${BASH_REMATCH[1]}
  path=${BASH_REMATCH[2]}
  ref=${BASH_REMATCH[3]}
  gh_raw "repos/$repo/contents/$path?ref=$ref" 2>/dev/null
}


yaml_jobs() {
  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function unquote(s,   s2) {
      s = trim(s)
      if (length(s) >= 2 && ((substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") ||
                             (substr(s, 1, 1) == "\047" && substr(s, length(s), 1) == "\047"))) {
        s2 = substr(s, 2, length(s) - 2)
        return s2
      }
      return s
    }
    function flush() {
      if (job != "") print job "\037" name "\037" uses
      job = ""
      name = ""
      uses = ""
    }
    BEGIN { in_jobs = 0; base = -1; job = ""; name = ""; uses = "" }
    /^[^ \t#]/ {
      if ($0 ~ /^jobs:[ \t]*(#.*)?$/) {
        in_jobs = 1
        base = -1
        next
      }
      if (in_jobs) { flush(); in_jobs = 0 }
    }
    !in_jobs { next }
    /^[ \t]*$/ { next }
    /^[ \t]*#/ { next }
    {
      match($0, /^[ \t]+/)
      ind = RLENGTH
      line = substr($0, ind + 1)
      if (base < 0) base = ind
      if (ind == base) {
        flush()
        if (line ~ /^[^:]+:/) {
          job = trim(substr(line, 1, index(line, ":") - 1))
        }
        next
      }
      if (ind == base + 2 && job != "") {
        if (line ~ /^name:/) {
          name = unquote(substr(line, 6))
        } else if (line ~ /^uses:/) {
          uses = unquote(substr(line, 6))
        }
      }
    }
    END { flush() }
  '
}

yaml_triggers() {
  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function unquote(s,   s2) {
      s = trim(s)
      if (length(s) >= 2 && ((substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") ||
                             (substr(s, 1, 1) == "\047" && substr(s, length(s), 1) == "\047"))) {
        s2 = substr(s, 2, length(s) - 2)
        return s2
      }
      return s
    }
    function strip_comment(s,   i, ch, quote) {
      quote = ""
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (quote != "") {
          if (ch == quote) quote = ""
        } else if (ch == "\"" || ch == "\047") {
          quote = ch
        } else if (ch == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t]/)) {
          return substr(s, 1, i - 1)
        }
      }
      return s
    }
    BEGIN { in_on = 0; base = -1 }
    in_on && /^[ \t]*$/ { next }
    in_on && /^[ \t]*#/ { next }
    in_on && /^[^ \t]/ { in_on = 0 }
    /^on:/ {
      in_on = 1
      base = -1
      rest = trim(substr($0, 4))
      rest = trim(strip_comment(rest))
      if (rest == "") next
      if (substr(rest, 1, 1) == "[" && substr(rest, length(rest), 1) == "]") {
        inner = substr(rest, 2, length(rest) - 2)
        n = split(inner, parts, ",")
        for (i = 1; i <= n; i++) {
          p = unquote(trim(parts[i]))
          if (p != "") print p
        }
        in_on = 0
      } else {
        print unquote(rest)
        in_on = 0
      }
      next
    }
    !in_on { next }
    {
      match($0, /^[ \t]+/)
      ind = RLENGTH
      if (base < 0) base = ind
      if (ind != base) next
      line = trim(strip_comment(substr($0, ind + 1)))
      if (line == "") next
      if (line ~ /^- /) {
        print unquote(trim(substr(line, 3)))
      } else if (line ~ /^[^:]+:/) {
        print unquote(trim(substr(line, 1, index(line, ":") - 1)))
      }
    }
  '
}


repo_workflows() {
  local repo=$1 ref=$2 tree path src
  tree=$(api_json "repos/$repo/git/trees/$ref?recursive=1") || return 1
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    src=$(gh_raw "repos/$repo/contents/$path?ref=$ref") || return 1
    WORKFLOW_PATHS+=("$path")
    WORKFLOWS["$path"]=$src
  done < <(jq -r '.tree // [] | .[].path // empty' <<<"$tree" \
    | grep -E '^\.github/workflows/.*\.ya?ml$' | LC_ALL=C sort)
}

dir_workflows() {
  local dir=$1 root key file
  root=$(printf '%s' "$dir" | sed -E 's#/?\.github/workflows/?$##')
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    if [[ -n $root ]]; then
      key=${file#"$root"/}
    else
      key=$file
    fi
    WORKFLOW_PATHS+=("$key")
    WORKFLOWS["$key"]=$(cat "$file")
  done < <(find "$dir" -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)
}

contexts_in() {
  local path
  for path in "${WORKFLOW_PATHS[@]}"; do
    local jobs_src
    jobs_src=$(yaml_jobs <<<"${WORKFLOWS[$path]}")
    contexts_of "$jobs_src" "" 0
  done
  local seen=" " context
  local unique=()
  for context in "${CONTEXTS[@]}"; do
    case $seen in
      *" $context "*) ;;
      *)
        seen+="$context "
        unique+=("$context")
        ;;
    esac
  done
  CONTEXTS=("${unique[@]}")
}

contexts_of() {
  local jobs_src=$1 prefix=$2 depth=$3
  local id name uses label key src
  while IFS=$'\x1f' read -r id name uses; do
    [[ -n $id ]] || continue
    if [[ -z $name ]]; then
      label=$id
    else
      label=$name
    fi
    if [[ -n $prefix ]]; then
      label="$prefix / $label"
    fi
    if [[ -z $uses ]]; then
      CONTEXTS+=("$label")
      continue
    fi
    key=${uses#./}
    if [[ -n ${WORKFLOWS[$key]+x} ]]; then
      src=${WORKFLOWS[$key]}
    else
      src=$(external_fetcher "$key") || src=""
    fi
    if [[ -z $src ]]; then
      UNRESOLVED+=("$label")
      continue
    fi
    if (( depth >= MAX_DEPTH )); then
      UNRESOLVED+=("$label")
      continue
    fi
    contexts_of "$(yaml_jobs <<<"$src")" "$label" $(( depth + 1 ))
  done <<<"$jobs_src"
}

pattern_matches() {
  local pattern=$1 context=$2
  awk -v p="$pattern" -v c="$context" '
    function esc(s,   out, i, ch) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (index("\\^$.[]|()*+?{}", ch) > 0) out = out "\\"
        out = out ch
      }
      return out
    }
    function build(p,   out, s, rest, e) {
      out = "^"
      while ((s = index(p, "${{")) > 0) {
        out = out esc(substr(p, 1, s - 1)) ".*"
        rest = substr(p, s)
        e = index(rest, "}}")
        if (e == 0) { p = rest; break }
        p = substr(rest, e + 2)
      }
      return out esc(p) "$"
    }
    BEGIN { exit(c ~ build(p) ? 0 : 1) }
  '
}


required_contexts() {
  jq -r '(.rules // []) | map(select(.type == "required_status_checks")) |
         map(.parameters.required_status_checks // []) | flatten |
         map(.context) | map(select(. != null)) | .[]' <<<"$1"
}

ruleset_label() {
  local rs=$1 name branches scope
  name=$(jq -r '.name // ""' <<<"$rs")
  branches=$(jq -r '[.conditions.ref_name.include? // [] | .[]] | join(", ")' <<<"$rs")
  if [[ -z $branches ]]; then
    scope="all branches"
  else
    scope=$branches
  fi
  if [[ -z $name ]]; then
    printf '%s\n' "$scope"
  else
    printf '`%s` (%s)\n' "$name" "$scope"
  fi
}

path_matches() {
  local pattern=$1 path=$2
  [[ $pattern == "~ALL" ]] && return 0
  awk -v p="$pattern" -v s="$path" '
    function esc(ch) {
      if (index("\\.^$|()[]{}+?", ch) > 0) return "\\" ch
      return ch
    }
    function glob(p,   out, i, ch, nextch) {
      out = "^"
      for (i = 1; i <= length(p); i++) {
        ch = substr(p, i, 1)
        if (ch == "*") {
          if (substr(p, i + 1, 1) == "*") {
            out = out ".*"
            i++
          } else {
            out = out "[^/]*"
          }
        } else if (ch == "?") {
          out = out "[^/]"
        } else if (ch == "[") {
          nextch = index(substr(p, i), "]")
          if (nextch == 0) {
            out = out "\\["
          } else {
            out = out substr(p, i, nextch)
            i += nextch - 1
          }
        } else {
          out = out esc(ch)
        }
      }
      return out "$"
    }
    BEGIN { exit(s ~ glob(p) ? 0 : 1) }
  '
}

policy_applies() {
  local policy=$1 path=$2 pattern
  if ! jq -e '(.conditions.workflow_path // null) != null' <<<"$policy" >/dev/null; then
    return 0
  fi
  while IFS= read -r pattern; do
    [[ -n $pattern ]] || continue
    if path_matches "$pattern" "$path"; then
      return 1
    fi
  done < <(jq -r '.conditions.workflow_path.exclude // [] | .[]' <<<"$policy")

  local -a included=()
  while IFS= read -r pattern; do
    [[ -n $pattern ]] || continue
    included+=("$pattern")
  done < <(jq -r '.conditions.workflow_path.include // [] | .[]' <<<"$policy")
  if (( ${#included[@]} == 0 )); then
    return 0
  fi
  for pattern in "${included[@]}"; do
    if path_matches "$pattern" "$path"; then
      return 0
    fi
  done
  return 1
}

policy_allows() {
  local policy=$1 event=$2
  jq -e --arg event "$event" '
    ([.rules[]? | select(.type == "restrict_action_events")] | length) as $count |
    if $count == 0 then true
    else
      ([.rules[]? | select(.type == "restrict_action_events") |
        (.parameters.allowed_events // [])[]] | index($event) != null)
    end
  ' <<<"$policy" >/dev/null
}

audit_policies() {
  local repo=$1 policies_known=$2 types_known=$3 types_json=$4
  local path entries=() policy applicable all_allowing allows_ptr
  if (( ! policies_known )); then
    summary+=("$repo: Actions policies were not read, so no entry workflow was checked")
    return
  fi

  declare -a policy_list=("${POLICY_LIST[@]}")
  for path in "${WORKFLOW_PATHS[@]}"; do
    if tr '\n' ' ' <<<"$(yaml_triggers <<<"${WORKFLOWS[$path]}")" | grep -q 'pull_request_target'; then
      entries+=("$path")
    fi
  done
  if (( ${#entries[@]} == 0 )); then
    summary+=("$repo: no workflow triggers on pull_request_target, so no event policy is needed")
    return
  fi
  if (( types_known )); then
    local uses_prt=0 type
    while IFS= read -r type; do
      [[ -n $type ]] || continue
      for candidate in "${PULL_REQUEST_TARGET_TYPES[@]}"; do
        [[ $type == "$candidate" ]] && uses_prt=1
      done
    done < <(jq -r '.[]?' <<<"$types_json")
    if (( ! uses_prt )); then
      summary+=("$repo: no check type is gated to pull_request_target, so the ${#entries[@]} workflow(s) that trigger on it gate nothing")
      return
    fi
  fi

  for path in "${entries[@]}"; do
    local -a allowing=()
    for policy in "${policy_list[@]}"; do
      jq -e '.enforcement == "active"' <<<"$policy" >/dev/null || continue
      policy_applies "$policy" "$path" || continue
      if policy_allows "$policy" "pull_request_target"; then
        allowing+=("$policy")
      fi
    done
    if (( ${#allowing[@]} == 0 )); then
      problems+=("$repo: no active Actions event policy allows \`pull_request_target\` for \`$path\`, so from 2026-12-02 the default policy blocks it and no pull request gets the contexts it waits for")
      continue
    fi

    local -a blocked=()
    local event allowed
    while IFS= read -r event; do
      [[ -n $event ]] || continue
      allowed=0
      for policy in "${allowing[@]}"; do
        if policy_allows "$policy" "$event"; then
          allowed=1
          break
        fi
      done
      (( allowed )) || blocked+=("$event")
    done < <(yaml_triggers <<<"${WORKFLOWS[$path]}")
    if (( ${#blocked[@]} > 0 )); then
      local joined
      joined=$(printf '%s\n' "${blocked[@]}" | LC_ALL=C sort | paste -sd, - | sed 's/,/, /g')
      warnings+=("$repo: \`$path\` also triggers on events its event policy does not allow ($joined), so those runs would stop")
    fi
  done

  summary+=("$repo: event policies checked against ${#entries[@]} workflow(s) that trigger on pull_request_target")
}

audit() {
  local repo=$1 policies_known=$2 types_known=$3 types_json=$4 rulesets_file=$5
  local ruleset context label caller reported_anywhere exhausted unused
  local -a required_anywhere=()

  CONTEXTS=()
  UNRESOLVED=()
  contexts_in
  local -a reported=("${CONTEXTS[@]}")

  exhausted="searched $(printf '%s\n' "${WORKFLOW_PATHS[@]}" | LC_ALL=C sort | paste -sd, - | sed 's/,/, /g')"

  while IFS= read -r ruleset; do
    [[ -n $ruleset ]] || continue
    if jq -e '.enforcement == "disabled"' <<<"$ruleset" >/dev/null; then
      warnings+=("$repo: ruleset $(ruleset_label "$ruleset") is disabled, so it gates nothing")
    fi
    while IFS= read -r context; do
      [[ -n $context ]] || continue
      required_anywhere+=("$context")
      local found=0 pattern
      for pattern in "${reported[@]}"; do
        if pattern_matches "$pattern" "$context"; then
          found=1
          break
        fi
      done
      (( found )) && continue

      caller=""
      for label in "${UNRESOLVED[@]}"; do
        if [[ $context == "$label / "* ]]; then
          caller=$label
          break
        fi
      done
      if [[ -n $caller ]]; then
        warnings+=("$repo: cannot verify \`$context\` required by ruleset $(ruleset_label "$ruleset"): the jobs of \`$caller\` are not readable from here")
      else
        problems+=("$repo: ruleset $(ruleset_label "$ruleset") requires \`$context\`, which no job reports ($exhausted)")
      fi
    done < <(required_contexts "$ruleset")
  done < <(jq -c '.[]' <<<"$rulesets_file")

  local -a unused_list=()
  local pattern needed
  for pattern in "${reported[@]}"; do
    if [[ $pattern == *'${{'* ]]; then
      continue
    fi
    needed=0
    for context in "${required_anywhere[@]}"; do
      if pattern_matches "$pattern" "$context"; then
        needed=1
        break
      fi
    done
    (( needed )) || unused_list+=("$pattern")
  done

  local ruleset_count
  ruleset_count=$(jq -s 'length' <<<"$rulesets_file")
  local line="$repo: ${#reported[@]} check name(s) from ${#WORKFLOW_PATHS[@]} workflow(s), $ruleset_count ruleset(s), ${#required_anywhere[@]} required context(s)"
  if (( ${#unused_list[@]} > 0 )); then
    line+=". Reported but required nowhere: $(printf '%s\n' "${unused_list[@]}" | LC_ALL=C sort | paste -sd, - | sed 's/,/, /g')"
  fi
  summary+=("$line")

  audit_policies "$repo" "$policies_known" "$types_known" "$types_json"
}


products_root() {
  local here
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  cd "$here/../.." && pwd
}

consumers_list() {
  local root path
  root=$(products_root)
  while IFS= read -r path; do
    [[ -n $path ]] || continue
    jq -r 'if type == "array" and all(type == "string") then .[] else error("expected a JSON array of repo strings") end' "$path"
  done < <(find "$root" -mindepth 2 -maxdepth 2 -name consumers.json | LC_ALL=C sort)
}

consumer_types() {
  local repo=$1 metadata
  if ! metadata=$(gh_raw "repos/$repo/contents/.github/metadata.json" 2>/dev/null); then
    return 1
  fi
  jq -c 'if has("types") then (.types // []) else null end' <<<"$metadata"
}

step_summary() {
  local body line path
  body=""
  for line in "$@"; do
    body+="- $line"$'\n'
  done
  body=${body%$'\n'}
  path=${GITHUB_STEP_SUMMARY:-}
  if [[ -z $path ]]; then
    printf '%s\n' "$body"
  else
    printf '### Ruleset contexts\n\n%s\n\n' "$body" >>"$path"
  fi
}


main() {
  local workflows="" rulesets="" policies="" repo=""
  while (( $# > 0 )); do
    local flag=$1
    shift
    case $flag in
      --repo) repo=${1-}; shift || true ;;
      --workflows) workflows=${1-}; shift || true ;;
      --rulesets) rulesets=${1-}; shift || true ;;
      --policies) policies=${1-}; shift || true ;;
      *) die "unknown argument: $flag" ;;
    esac
  done

  local fetcher_repo
  if [[ -n $workflows || -n $rulesets ]]; then
    if [[ -z $workflows || -z $rulesets ]]; then
      die "--workflows and --rulesets go together"
    fi
    dir_workflows "$workflows"
    local exported
    exported=$(cat "$rulesets") || die "could not read $rulesets"
    if jq -e 'type == "object"' <<<"$exported" >/dev/null; then
      exported=$(jq -c '.rulesets // .' <<<"$exported")
    fi
    local -a policy_list=()
    local policies_known=0
    if [[ -n $policies ]]; then
      policies_known=1
      local listed
      listed=$(cat "$policies") || die "could not read $policies"
      if jq -e 'type == "object"' <<<"$listed" >/dev/null; then
        listed=$(jq -c '.policies // .' <<<"$listed")
      fi
      while IFS= read -r line; do
        [[ -n $line ]] || continue
        policy_list+=("$line")
      done < <(jq -c '.[]' <<<"$listed")
    fi
    POLICY_LIST=("${policy_list[@]}")

    local types_json="" types_known=0
    if [[ -n $repo ]]; then
      if types_json=$(consumer_types "$repo"); then
        if [[ $types_json == "null" ]]; then
          types_known=0
        else
          types_known=1
        fi
      fi
    fi
    audit "${repo:-$workflows}" "$policies_known" "$types_known" "$types_json" "$exported"
  else
    local -a repos=()
    if [[ -n $repo ]]; then
      repos=("$repo")
    else
      while IFS= read -r line; do
        [[ -n $line ]] || continue
        repos+=("$line")
      done < <(consumers_list)
    fi
    local name
    for name in "${repos[@]}"; do
      local info tree listed detail policy details policies_json
      local -a detail_list=() policy_list=()
      if ! info=$(api_json "repos/$name"); then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read repository")
        continue
      fi
      local default_branch
      default_branch=$(jq -r '.default_branch // empty' <<<"$info")
      if [[ -z $default_branch ]] || ! repo_workflows "$name" "$default_branch"; then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read workflows")
        continue
      fi
      if ! listed=$(api_json "repos/$name/rulesets"); then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read rulesets")
        continue
      fi
      local ok=1 rsid
      while IFS= read -r rsid; do
        [[ -n $rsid ]] || continue
        if detail=$(api_json "repos/$name/rulesets/$rsid"); then
          detail_list+=("$detail")
        else
          ok=0
          break
        fi
      done < <(jq -r '.[] | .id' <<<"$listed")
      if (( ! ok )); then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read a ruleset")
        continue
      fi
      if ! policies_json=$(api_json "repos/$name/actions/policies"); then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read Actions policies")
        continue
      fi
      while IFS= read -r pid; do
        [[ -n $pid ]] || continue
        if policy=$(api_json "repos/$name/actions/policies/$pid"); then
          policy_list+=("$policy")
        else
          ok=0
          break
        fi
      done < <(jq -r '.policies // [] | .[] | .id' <<<"$policies_json")
      if (( ! ok )); then
        problems+=("$name: could not read its rulesets, Actions policies or workflows: could not read an Actions policy")
        continue
      fi
      POLICY_LIST=("${policy_list[@]}")
      local types_json="" types_known=0
      if types_json=$(consumer_types "$name"); then
        if [[ $types_json != "null" ]]; then
          types_known=1
        fi
      fi
      local rs_json="[]"
      if (( ${#detail_list[@]} > 0 )); then
        rs_json=$(printf '%s\n' "${detail_list[@]}" | jq -s '.')
      fi
      audit "$name" 1 "$types_known" "$types_json" "$rs_json"
    done
  fi

  local warning problem
  for warning in "${warnings[@]}"; do
    echo "::warning::$warning"
  done
  for problem in "${problems[@]}"; do
    echo "::error::$problem"
  done
  step_summary "${summary[@]}" "${warnings[@]}" "${problems[@]}"

  if (( ${#problems[@]} == 0 )); then
    echo "every required context has a provider"
    return 0
  fi
  echo "${#problems[@]} problem(s)"
  return 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
