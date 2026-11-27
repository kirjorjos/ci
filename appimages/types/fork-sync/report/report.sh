#!/usr/bin/env bash
# One issue per fork, updated rather than duplicated: a failing run appends to it, and the first
# clean run closes it. The issue is the place a replay is handed back to a human.
set -euo pipefail

: "${GITHUB_REPOSITORY:?}" "${GITHUB_RUN_ID:?}" "${GH_TOKEN:?}"

issues=${APPIMAGE_FORK_SYNC_ISSUES:-1}
failures=${FAILURES:-[]}
run_url="https://github.com/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
label=upstream-sync
open_issue=$(
  gh issue list --repo "$GITHUB_REPOSITORY" --label "$label" --state open \
    --json number --jq '.[0].number // empty'
)

count=$(jq 'length' <<<"$failures")

if (( count == 0 )); then
  if [[ -n $open_issue ]]; then
    gh issue comment "$open_issue" --repo "$GITHUB_REPOSITORY" \
      --body "Recovered: the nightly sync completed with every branch replayed. Closing. (${run_url})"
    gh issue close "$open_issue" --repo "$GITHUB_REPOSITORY"
  fi
  exit 0
fi

(( issues == 1 )) || exit 0

rows=$(jq -r '.[] | "| `\(.branch)` | \(.reason) |"' <<<"$failures")
body=$(cat <<EOF
The nightly upstream sync could not finish automatically. Each branch below was left at its last
good tip — nothing partially replayed was pushed.

| Branch | What happened |
|---|---|
${rows}

Run: ${run_url}

To resolve locally:

\`\`\`bash
git fetch origin
git switch <branch>
git fetch https://github.com/<upstream>.git <branch>
git log --oneline origin/<branch>..FETCH_HEAD   # the commits the job could not place
\`\`\`

Then place the change by hand (or rewrite the custom commit), push, and run the workflow again. If
the failure is a merge from \`develop\` into a release branch, merge your own \`develop\` into that
release branch and push it; the next run will see it as done.
EOF
)

if [[ -n $open_issue ]]; then
  gh issue comment "$open_issue" --repo "$GITHUB_REPOSITORY" --body "$body"
else
  gh issue create --repo "$GITHUB_REPOSITORY" \
    --title "upstream-sync: automatic replay needs a hand" \
    --body "$body" \
    --label "$label" \
    --assignee "$GITHUB_REPOSITORY_OWNER"
fi
