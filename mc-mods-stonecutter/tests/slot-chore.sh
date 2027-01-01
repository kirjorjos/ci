#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
name=$(basename "$root")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

run_sh="$root/types/slot/run/run.sh"
slot_sh="$root/types/slot/run/slot.sh"
for file in "$run_sh" "$slot_sh"; do
  if [[ ! -f "$file" ]]; then
    echo "::error::$name: no slot implementation at $file"
    exit 1
  fi
done

status=0
mkdir -p "$work/action"
cp "$run_sh" "$work/action/run.sh"
cat > "$work/action/slot.sh" <<'STUB'
printf '%s\n' "$@" > "$CAPTURE_ARGS"
STUB
chmod +x "$work/action/run.sh" "$work/action/slot.sh"

run_action() {
  local out=$1
  shift
  CAPTURE_ARGS=$out \
  GITHUB_ACTION_PATH="$work/action" \
  REPO=acme/widget \
  GH_TOKEN=stub \
  "$@" bash "$work/action/run.sh"
}

sha=$(printf 'a%.0s' {1..40})

: > "$work/take-chore.args"
if ! run_action "$work/take-chore.args" \
  env MODE=take-chore SHA="$sha" TARGET=development FORK=false MINUTES=90; then
  echo "::error::$name: take-chore rejected the action's default empty inputs"
  status=1
fi
mapfile -t args < "$work/take-chore.args"
expected=("take" "--kind" "chore" "--sha" "$sha" "--fork" "false" "--minutes" "90" "--target" "development")
if [[ "${args[*]}" != "${expected[*]}" ]]; then
  echo "::error::$name: take-chore built [${args[*]}] instead of [${expected[*]}]"
  status=1
fi

: > "$work/release.args"
if ! run_action "$work/release.args" \
  env MODE=release SHA="$sha" TARGET=development; then
  echo "::error::$name: release rejected the action's empty pull request input"
  status=1
fi
mapfile -t args < "$work/release.args"
expected=("release" "--sha" "$sha" "--target" "development")
if [[ "${args[*]}" != "${expected[*]}" ]]; then
  echo "::error::$name: release built [${args[*]}] instead of [${expected[*]}]"
  status=1
fi

: > "$work/take-pr.args"
if ! run_action "$work/take-pr.args" \
  env MODE=take PR=42 SHA="$sha" TARGET=1.21.1/development COMPARE=1.21.1/development \
    FORK=true HEAD_REPO=someone/widget MINUTES=90; then
  echo "::error::$name: take rejected the pull request inputs"
  status=1
fi
mapfile -t args < "$work/take-pr.args"
expected=("take" "--kind" "pr" "--sha" "$sha" "--fork" "true" "--minutes" "90" \
  "--pr" "42" "--target" "1.21.1/development" "--compare" "1.21.1/development" \
  "--head-repo" "someone/widget")
if [[ "${args[*]}" != "${expected[*]}" ]]; then
  echo "::error::$name: take built [${args[*]}] instead of [${expected[*]}]"
  status=1
fi

if ! env REPO=acme/widget GH_TOKEN=stub bash -s -- "$slot_sh" "$sha" "$work" <<'TEST'
set -uo pipefail
module=$1
sha=$2
work=$3
errfile="$work/slot.err"
source "$module"

take() {
  printf 'take-mc=%s kind=%s spec=%s\n' "$1" "$2" "$3"
}

out=$(main take --kind chore --sha "$sha" --target 1.21.1/development --minutes 1)
code=$?
[[ $code == 0 ]] || { echo "chore take exited $code"; exit 1; }
[[ $out == take-mc=1.21.1\ kind=chore\ spec=* ]] || { echo "chore take resolved: $out"; exit 1; }
[[ $(jq -r '.pr' <<<"${out#*spec=}") == "" ]] || { echo "chore take set a pull request: $out"; exit 1; }
[[ $(jq -r '.sha' <<<"${out#*spec=}") == "$sha" ]] || { echo "chore take lost the sha: $out"; exit 1; }

if main take --kind pr --sha "$sha" --target development >/dev/null 2>"$errfile"; then
  echo "pr take without --pr succeeded"
  exit 1
fi
grep -q 'the following arguments are required: --pr' "$errfile" \
  || { echo "pr take did not name the missing --pr: $(cat "$errfile")"; exit 1; }

release() {
  printf 'release-mc=%s pr=%s sha=%s\n' "$1" "$2" "$3"
}

out=$(main release --sha "$sha" --target 1.21.1/development)
code=$?
[[ $code == 0 ]] || { echo "chore release exited $code"; exit 1; }
[[ $out == "release-mc=1.21.1 pr= sha=$sha" ]] || { echo "chore release resolved: $out"; exit 1; }

if main release --target development >/dev/null 2>"$errfile"; then
  echo "release without --pr or --sha succeeded"
  exit 1
fi
grep -q 'the following arguments are required: --pr or --sha' "$errfile" \
  || { echo "empty release did not name the missing arguments: $(cat "$errfile")"; exit 1; }
TEST
then
  echo "::error::$name: slot.sh rejected the chore flow"
  status=1
fi

(( status == 0 )) || exit 1
echo "slot chore ok"
