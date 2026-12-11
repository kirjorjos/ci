#!/usr/bin/env bash
# Pins the lifecycle label decisions: which numbers a branch name or a pull request body names, which
# numbers are refused, and which label each mode writes.
#
# The three labels are the record of where an issue is, and every one of them is applied from data
# the agent controls - a branch name and a pull request body. A parser that reads one number too many
# labels an unrelated issue, and a mode that writes the wrong label says a fix shipped when it has
# only landed on development. Neither shows up as a failed check, so this pins both.
#
# Nothing here touches GitHub: `gh` is a stub that records each call and answers the one read the
# script makes.
#
#   bash mc-mods-stonecutter/tests/issue-labels.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
name=$(basename "$root")
script=$root/types/issue-labels/issue-labels.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
# Answers `gh api repos/<owner>/<name>/issues/<n>` for the numbers the caller stubbed, and records
# everything else. An unknown number fails like the API does, which is how the script learns to skip
# a branch that names nothing.
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
case "$1" in
  api)
    path="${2#repos/}"
    rest=${path#*/}
    n=${rest##*/}
    if grep -qx -- "$n" <<<"${FAKE_GH_PRS:-}"; then
      printf '{"number":%s,"state":"open","pull_request":{"url":"https://example.invalid"}}\n' "$n"
    elif grep -qx -- "$n" <<<"${FAKE_GH_ISSUES:-}"; then
      printf '{"number":%s,"state":"%s"}\n' "$n" "${FAKE_GH_STATE:-open}"
    else
      exit 1
    fi
    ;;
esac
exit 0
SH
chmod +x "$work/bin/gh"

failed=0
log=$work/log

run() { # mode, branch, pr-body, issues, [pull-requests], [state]
  : > "$log"
  env -i \
    PATH="$work/bin:$PATH" \
    FAKE_GH_LOG="$log" \
    FAKE_GH_ISSUES="$4" \
    FAKE_GH_PRS="${5-}" \
    FAKE_GH_STATE="${6:-open}" \
    REPO=acme/widget \
    MODE="$1" \
    BRANCH="$2" \
    PR_BODY="$3" \
    GITHUB_OUTPUT=/dev/null \
    bash "$script" > "$work/out" 2>&1
  status=$?
  if (( status != 0 )); then
    echo "::error::$name/types/issue-labels exited $status (mode=$1 branch=$2)"
    cat "$work/out"
    failed=1
  fi
}

said() { # description, pattern the run reported
  if ! grep -q -- "$2" "$work/out"; then
    echo "::error::$1: expected the run to report '$2'; it printed:"
    sed 's/^/    /' "$work/out"
    failed=1
  fi
}

want() { # description, pattern
  if ! grep -qF -- "$2" "$log"; then
    echo "::error::$1: expected gh to be called with '$2'; it was called with:"
    sed 's/^/    gh /' "$log"
    failed=1
  fi
}

reject() { # description, pattern
  if grep -qF -- "$2" "$log"; then
    echo "::error::$1: gh must not be called with '$2'; it was called with:"
    sed 's/^/    gh /' "$log"
    failed=1
  fi
}

# A branch carries every issue it names, in the order it names them.
run branch 'development-issue-42+57' '' $'42\n57'
want 'a two-issue branch drops unaddressed from the first' \
  'issue edit 42 --repo acme/widget --remove-label unaddressed'
want 'a two-issue branch drops unaddressed from the second' \
  'issue edit 57 --repo acme/widget --remove-label unaddressed'
reject 'a branch mode writes fixed-in-dev' '--add-label fixed-in-dev'
reject 'a branch mode comments' 'repos/acme/widget/issues/42/comments'

# The merge is what marks the fix as landed, and the pull request body is where a retargeted or
# renamed pull request still names its issue. Every closing keyword counts, in any case.
run merged 'renamed-by-hand' $'Fixes #42\ncloses #43' $'42\n43'
want 'the merge marks a fixed issue' 'issue edit 42 --repo acme/widget --add-label fixed-in-dev'
want 'a closing keyword in the body marks the second issue' \
  'issue edit 43 --repo acme/widget --add-label fixed-in-dev'
want 'the merge takes unaddressed off too' \
  'issue edit 42 --repo acme/widget --remove-label unaddressed'
reject 'the merge writes resolved, which the release owns' '--add-label resolved'

# A number that is a pull request, or does not exist at all, is not an issue: warn, do not write.
run merged 'development-issue-99' 'Fixes #404' $'42' $'99'
reject 'a pull request number is never labelled' 'issue edit 99'
said 'a pull request number is reported as one' '::warning::acme/widget#99 is a pull request'
said 'a missing number is reported as missing' '::warning::acme/widget#404 is named here but no such issue'
reject 'a missing number is never labelled' 'issue edit 404'

# Warnings do not fail the run: a branch naming an unknown issue is a typo, not a broken gate.
run merged 'development-issue-100' '' $'42'
said 'an unknown issue warns' '::warning::acme/widget#100 is named here but no such issue'
reject 'an unknown issue is never labelled' 'issue edit 100'

# A branch that names no issue writes nothing, which is what keeps a feature branch from touching
# whatever number it happens to contain.
run branch 'development-camera-42' '' $'42'
reject 'a non-conforming branch names no issue' 'issue edit 42'

run branch 'development-issue-42' '' $'42'
want 'a conforming branch is still read' 'issue edit 42 --repo acme/widget --remove-label unaddressed'

# A close names its issue instead of shipping a branch to read it from, and the only tag it may take
# off is the one that says nothing has happened - the issue is closed, so something has.
: > "$log"
env -i \
  PATH="$work/bin:$PATH" \
  FAKE_GH_LOG="$log" \
  FAKE_GH_ISSUES=$'42' \
  FAKE_GH_STATE=closed \
  REPO=acme/widget \
  MODE=closed \
  ISSUE_NUMBER=42 \
  BRANCH='' \
  PR_BODY='' \
  GITHUB_OUTPUT=/dev/null \
  bash "$script" > "$work/out" 2>&1 || {
  echo "::error::$name/types/issue-labels exited non-zero for a close"
  cat "$work/out"
  failed=1
}
want 'a close takes unaddressed off the issue it names' \
  'issue edit 42 --repo acme/widget --remove-label unaddressed'
reject 'a close invents a fixed-in-dev' '--add-label fixed-in-dev'
reject 'a close invents a resolved' '--add-label resolved'

(( failed == 0 )) || exit 1
echo "$name/tests/issue-labels.sh: all decisions hold"
