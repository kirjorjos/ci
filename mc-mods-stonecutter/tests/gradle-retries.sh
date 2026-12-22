#!/usr/bin/env bash
# Pins the retry wrapper every long Gradle run in a node leg goes through.
#
# A leg that cannot fetch a plugin or a module failed on the network, not on the code: the plugin
# portal was down, or a mirror returned a 502. The wrapper retries those until the job's own timeout
# is what stops it, and leaves every other failure alone on the first attempt - a suite that is
# genuinely red must not be retried into a pass, and a test run must not wait minutes for a verdict
# it already has.
#
#   bash mc-mods-stonecutter/tests/gradle-retries.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# extract <workflow> <output> - the wrapper's own body, dedented. A `run: |` body is indented under
# its `run:`, and the function closes at the first line that is only its `}`.
extract() {
  awk '
    /^ +gradle_with_retries\(\) \{$/ { grab = 1 }
    grab {
      match($0, /^ */)
      print substr($0, RLENGTH + 1)
    }
    grab && /^ +\}$/ { exit }
  ' "$1" > "$2"
  if [[ ! -s "$2" ]]; then
    echo "could not extract the Gradle retry wrapper from $1" >&2
    exit 1
  fi
}

# A stub Gradle: `outage` fails with the plugin-portal message for its first two runs, `real` fails
# with a task failure, anything else succeeds. Every invocation is counted.
stub() {
  cat > "$work/gradlew" <<'EOF'
#!/usr/bin/env bash
echo run >> "$ATTEMPTS"
runs=$(wc -l < "$ATTEMPTS")
case "${1:-}" in
  outage)
    if (( runs < 3 )); then
      echo "FAILURE: Build failed with an exception." >&2
      echo >&2
      echo "* What went wrong:" >&2
      echo "Plugin [id: 'org.gradle.toolchains.foojay-resolver-convention', version: '1.0.0'] was not found in any of the following sources:" >&2
      echo >&2
      echo "* Try:" >&2
      exit 1
    fi
    ;;
  real)
    # The game closes its integrated-server socket on every run, so a test failure's console
    # output carries a network signature that is not Gradle failing to fetch anything.
    echo "java.net.SocketException: Connection reset" >&2
    echo "FAILURE: Build failed with an exception." >&2
    echo >&2
    echo "* What went wrong:" >&2
    echo "Execution failed for task ':test-1.20.1-fabric'." >&2
    echo "> There were failing tests. See the report at: file:///tmp/report/index.html" >&2
    echo >&2
    echo "* Try:" >&2
    exit 1
    ;;
esac
echo "BUILD SUCCESSFUL"
EOF
  chmod +x "$work/gradlew"
}

export ATTEMPTS="$work/attempts"
export RUNNER_TEMP="$work"
cd "$work" || exit 1
stub

# `sleep` is what the wrapper backs off with; a function shadows the builtin, so the test spends no
# wall clock proving the backoff exists.
sleep() { :; }

fail() {
  echo "FAIL $1" >&2
  exit 1
}

check() {
  local workflow=$1 fn="$work/fn.sh" status runs
  extract "$workflow" "$fn" || exit 1

  # An outage is retried: the third run is the one that works.
  : > "$ATTEMPTS"
  (
    # shellcheck disable=SC1090
    . "$fn"
    gradle_with_retries outage
  ) > /dev/null 2>&1
  status=$?
  runs=$(wc -l < "$ATTEMPTS")
  [[ $status -eq 0 ]] || fail "$workflow: an outage that cleared on the third run still failed ($status)"
  [[ $runs -eq 3 ]] || fail "$workflow: an outage was tried $runs times, wanted 3"

  # A real failure is not: one attempt, and the leg is red.
  : > "$ATTEMPTS"
  (
    # shellcheck disable=SC1090
    . "$fn"
    gradle_with_retries real
  ) > /dev/null 2>&1
  status=$?
  runs=$(wc -l < "$ATTEMPTS")
  [[ $status -eq 1 ]] || fail "$workflow: a real failure came back $status, wanted 1"
  [[ $runs -eq 1 ]] || fail "$workflow: a real failure was tried $runs times, wanted 1"
}

check "$root/../.github/workflows/type-node-matrix.yml"
check "$root/templates/.github/workflows/node-suites.yml"
check "$root/templates/.github/workflows/release.yml"

echo "ok - the Gradle retry wrapper retries an outage and leaves a real failure red"
