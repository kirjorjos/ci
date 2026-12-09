#!/usr/bin/env bash
# Pins how the queue treats a grant whose pull request has moved on.
#
# A push supersedes the run that holds a slot, concurrency cancels that run, and a cancelled run
# never reaches its `release` job - so before this the holder stayed until its 90-minute lease ran
# out, with work queued behind it. Seen on 2026-12-09: PR #422's 13:58 grant was still held at
# 15:37, and the next push was granted only after the lease expired.
#
# The recovery has two halves, and both are pinned here against a stub `gh`
# (`tests/fake-gh` is the other one; this test writes its own because it answers API reads):
# `prune` drops a holder whose pull request heads another commit, and `cancel_stale` cancels the
# superseded runs - force-cancelling the ones that never started, which is what frees the
# concurrency group the replacement run is waiting on.
#
# Both products carry this queue (`mc-mods-stonecutter` takes and releases it, `mc-mods-
# version-branches` runs the scheduler), so both copies are exercised.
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
for module in \
  "$root/../mc-mods-stonecutter/types/slot/run/test_slot.py" \
  "$root/../mc-mods-version-branches/types/slot/run/test_slot.py"
do
  if [[ ! -f "$module" ]]; then
    echo "::error::$name: no slot implementation at $module"
    status=1
    continue
  fi
  env \
    REPO=acme/widget \
    GH_TOKEN=stub \
    FAKE_GH_DIR="$work/state" \
    PATH="$work/bin:$PATH" \
    python3 - "$module" <<'PY' || status=1
import importlib.util
import json
import os
import pathlib
import sys

module = pathlib.Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("slot_under_test", module)
slot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(slot)

state_dir = pathlib.Path(os.environ["FAKE_GH_DIR"])
calls_path = state_dir / "calls"
problems = []

# One PR, three kinds of run: one that never started (the deadlock), one running, one that belongs
# to the post-merge chore and must be left alone.
RUNS = {"workflow_runs": [
    {"id": 101, "name": "PR validation", "event": "pull_request_target", "status": "queued"},
    {"id": 102, "name": "Shared CI", "event": "pull_request", "status": "in_progress"},
    {"id": 103, "name": "Post-merge screenshot baselines", "event": "workflow_run", "status": "queued"},
    {"id": 104, "name": "Node suites", "event": "pull_request", "status": "completed"},
]}


def reset(pr_state: dict | None, runs: dict = RUNS, pr_fails: bool = False) -> None:
    calls_path.write_text("")
    (state_dir / "runs.json").write_text(json.dumps(runs))
    if pr_state is None:
        (state_dir / "pr.json").unlink(missing_ok=True)
    else:
        (state_dir / "pr.json").write_text(json.dumps(pr_state))
    (state_dir / "pr-fails").unlink(missing_ok=True)
    if pr_fails:
        (state_dir / "pr-fails").write_text("")


def calls() -> list[str]:
    return [line for line in calls_path.read_text().splitlines() if line.strip()]


def queue(holder: dict | None, entries: list | None = None) -> dict:
    return {"mc": "unversioned", "seq": 5, "holder": holder, "entries": entries or [], "last_runs": {}}


def grant(sha: str, pr: str = "422") -> dict:
    # A live lease granted a minute ago: every case below has to be decided by the pull request's
    # state, not by an expired lease doing the work.
    return {
        "id": "e-3",
        "kind": "pr",
        "pr": pr,
        "sha": sha,
        "granted_at": slot.iso(slot.now() - 60),
        "lease_until": slot.iso(slot.now() + 89 * 60),
    }


def entry(sha: str, pr: str = "422") -> dict:
    return {
        "id": "e-4",
        "kind": "pr",
        "pr": pr,
        "sha": sha,
        "tier": 0,
        "seq": 4,
        "overtaken": 0,
        "enqueued_at": "2026-12-09T15:37:54Z",
    }


# 1. The holder's pull request now heads another commit: the grant is dead, and the runs of the
#    commit it took are cancelled so the replacement run can start.
reset({"state": "open", "sha": "b" * 40})
pruned = queue(grant("a" * 40))
slot.prune(pruned, force=False)
if pruned.get("holder") is not None:
    problems.append("a holder whose pull request moved on kept the slot")
verb_of = {}
for call in calls():
    for run_id in (101, 102, 103, 104):
        if f"/actions/runs/{run_id}/" in call:
            verb_of[run_id] = call.rsplit("/", 1)[-1]
if verb_of.get(101) != "force-cancel":
    problems.append(f"the queued superseded run was not force-cancelled (calls: {verb_of})")
if verb_of.get(102) != "cancel":
    problems.append(f"the running superseded run was not cancelled (calls: {verb_of})")
if 103 in verb_of:
    problems.append("the post-merge chore's run was cancelled: a push's chore is not superseded work")
if 104 in verb_of:
    problems.append("a completed run was cancelled")

# 2. The holder still heads its pull request: nothing is reclaimed and nothing is cancelled.
reset({"state": "open", "sha": "a" * 40})
pruned = queue(grant("a" * 40))
slot.prune(pruned, force=False)
if not pruned.get("holder"):
    problems.append("a live holder was reclaimed")
cancels = [call for call in calls() if "/actions/runs/" in call]
if cancels:
    problems.append(f"a live holder's grant cancelled runs: {cancels}")

# 3. A failed lookup proves nothing - the grant stays. Reclaiming on an API hiccup would run two
#    matrices at once.
reset(None, pr_fails=True)
pruned = queue(grant("a" * 40))
slot.prune(pruned, force=False)
if not pruned.get("holder"):
    problems.append("a holder was reclaimed on a failed pull request lookup")
cancels = [call for call in calls() if "/actions/runs/" in call]
if cancels:
    problems.append(f"a failed lookup still cancelled runs: {cancels}")

# 4. A queued entry whose pull request moved on is dropped and its runs cancelled too - a waiting
#    run that was never granted is the same superseded work.
reset({"state": "open", "sha": "b" * 40})
pruned = queue(None, [entry("a" * 40)])
slot.prune(pruned, force=False)
if pruned.get("entries"):
    problems.append("a queued entry whose pull request moved on was kept")
if not any("/force-cancel" in call for call in calls()):
    problems.append(f"a dropped entry's queued runs were not cancelled (calls: {calls()})")

# 5. A closed pull request is a move as well: its run is not cancelled by anything else.
reset({"state": "closed", "sha": "a" * 40})
pruned = queue(grant("a" * 40))
slot.prune(pruned, force=False)
if pruned.get("holder") is not None:
    problems.append("a holder whose pull request closed kept the slot")

if problems:
    for problem in problems:
        print(f"::error::{module}: {problem}")
    sys.exit(1)
print(f"{module.parent}: slot supersede ok")
PY
done

(( status == 0 )) || exit 1
echo "slot supersede ok"
