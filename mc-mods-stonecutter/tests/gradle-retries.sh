#!/usr/bin/env bash
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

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

sleep() { :; }

fail() {
  echo "FAIL $1" >&2
  exit 1
}

check() {
  local workflow=$1 fn="$work/fn.sh" status runs
  extract "$workflow" "$fn" || exit 1

  : > "$ATTEMPTS"
  (
    . "$fn"
    gradle_with_retries outage
  ) > /dev/null 2>&1
  status=$?
  runs=$(wc -l < "$ATTEMPTS")
  [[ $status -eq 0 ]] || fail "$workflow: an outage that cleared on the third run still failed ($status)"
  [[ $runs -eq 3 ]] || fail "$workflow: an outage was tried $runs times, wanted 3"

  : > "$ATTEMPTS"
  (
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
