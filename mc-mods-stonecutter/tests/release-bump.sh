#!/usr/bin/env bash
# Pins two things the prepare step got wrong on the 6.0.0 release:
#
# 1. The number a release increments is the one the last tag published. `development` carries the
#    release in flight already incremented (it declared 5.0.0 after v4.0.1 shipped), so bumping the
#    declared number planned 6.0.0 from a tree whose notes were written for 5.0.0.
# 2. A pull request the default token opens starts no workflow run, so the promotion arrived with no
#    checks and the release job's wait gave up on a promotion nothing had validated. The promotion
#    must stay authored by `github-actions[bot]` (the rule on `main`), so the app token marks the
#    draft ready instead: `ready_for_review` is the event the promotion's validation answers.
# 3. A run that merged the promotion and then failed before tagging (the 5.0.0 release died in the
#    whole-tree build) leaves `main` declaring the version with no tag. Dispatching again has
#    nothing to promote, so the release resumes at the build rather than opening an empty PR.
#
# The step is extracted from release.yml rather than copied. `gh` and `git` are stubs: the contents
# API is a file in the state directory, and every pull request call is logged with the token it used.
#
#   bash mc-mods-stonecutter/tests/release-bump.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

prepare=$work/prepare.py
awk '
  /name: Preflight, bump and promote$/ { step = 1 }
  step && /python3 - <<.PY.$/ {
    grab = 1
    match($0, /^ */)
    indent = RLENGTH
    next
  }
  grab {
    line = substr($0, indent + 1)
    if (line == "PY") exit
    print line
  }
' "$workflow" > "$prepare"

if [[ ! -s "$prepare" ]]; then
  echo "::error::$workflow: could not extract the prepare step" >&2
  exit 1
fi
python3 -m py_compile "$prepare" || {
  echo "::error::$workflow: the prepare step's Python does not compile once extracted"
  exit 1
}

# The state the release job found: v4.0.1 is the last release, and the tree declares the number of
# the release that never happened.
cat > "$state/gradle.properties" <<'EOF'
minecheck.version=6.0.0
EOF
printf 'minecheck.version=4.0.1\n' > "$state/main-gradle.properties"
printf '# Changelog\n\nAdd a thing\n' > "$state/CHANGELOG.md"
: > "$state/calls.jsonl"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env python3
"""A stand-in for `gh` that answers only what release.yml's prepare step asks.

The branch's files live in FAKE_STATE, so the version the step leaves behind is what the test
asserts on. Every pull request call is appended to `calls.jsonl` with its arguments and the token
that made it, which is how the test tells the app's `ready_for_review` from no event at all.
"""
import base64
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

state = pathlib.Path(os.environ["FAKE_STATE"])
log = state / "calls.jsonl"

argv = sys.argv[1:]
if not argv:
    sys.exit("stub gh: no arguments")
mode = argv.pop(0)


def record(call, args):
    with log.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps({
            "call": call,
            "args": args,
            "token": os.environ.get("GH_TOKEN"),
        }) + "\n")


def die(message):
    sys.stderr.write(f"gh: {message}\n")
    sys.exit(1)


def emit(text, jq):
    if jq is None:
        sys.stdout.write(text)
        return
    done = subprocess.run(["jq", "-r", jq], input=text, text=True, capture_output=True)
    if done.returncode != 0:
        sys.stderr.write(done.stderr)
        sys.exit(1)
    sys.stdout.write(done.stdout)


if mode == "label":
    sys.exit(0)

if mode == "run":
    sys.stdout.write("[]\n")
    sys.exit(0)

if mode == "release":
    # Whether the tag exists and has a release, which is what tells a re-dispatch that the release
    # is done rather than half-published. The tag fixture follows FAKE_TAG_EXISTS; a tag without a
    # release answers "not found" the way `gh release view` does.
    if argv and argv[0] == "view":
        tag = argv[1] if len(argv) > 1 else ""
        tags = ["v5.0.0", "v4.0.1"] if os.environ.get("FAKE_TAG_EXISTS") == "1" else ["v4.0.1"]
        if tag not in tags:
            sys.stderr.write("release not found\n")
            sys.exit(1)
        if tag == "v5.0.0" and os.environ.get("FAKE_RELEASE_EXISTS") == "0":
            sys.stderr.write("release not found\n")
            sys.exit(1)
        sys.exit(0)
    die(f"unsupported release command {argv[:1]}")

if mode == "issue":
    # The issues a release ships, which is where the bump comes from. `--label fixed-in-dev` and
    # `--state open` are the step's own questions; the answer is the whole list it asked for.
    if argv and argv[0] == "list":
        sys.stdout.write(os.environ.get("FAKE_ISSUES", "[]") + "\n")
        sys.exit(0)
    die(f"unsupported issue command {argv[:1]}")

if mode == "pr":
    command = argv[0] if argv else ""
    if command == "list":
        sys.stdout.write(os.environ.get("FAKE_PR_LIST", "[]") + "\n")
        sys.exit(0)
    if command == "checks":
        sys.stdout.write(os.environ.get("FAKE_CHECKS", "[]") + "\n")
        sys.exit(0)
    if command == "edit":
        record("pr edit", argv)
        sys.exit(0)
    if command == "create":
        record("pr create", argv)
        sys.stdout.write("https://github.com/acme/widget/pull/7\n")
        sys.exit(0)
    if command == "view":
        sys.stdout.write('{"isDraft": %s}\n' % os.environ.get("FAKE_DRAFT", "true"))
        sys.exit(0)
    if command == "ready":
        record("pr ready", argv)
        sys.exit(0)
    die(f"unsupported pr command {command!r}")

if mode != "api":
    die(f"unsupported command {mode!r}")

method = "GET"
path = None
body = None
raw = False
jq = None
i = 0
while i < len(argv):
    arg = argv[i]
    if arg == "--jq":
        jq = argv[i + 1]
        i += 2
    elif arg in ("-X", "--method"):
        method = argv[i + 1].upper()
        i += 2
    elif arg == "-H":
        raw = "vnd.github.raw" in argv[i + 1]
        i += 2
    elif arg == "--input":
        body = json.loads(pathlib.Path(argv[i + 1]).read_text())
        i += 2
    elif arg.startswith("-"):
        i += 1
    else:
        path = path or arg
        i += 1

if path is None:
    die("no API path")

contents = re.fullmatch(r"repos/[^/]+/[^/]+/contents/([^?]+)(?:\?ref=([^&]*))?", path)
if contents:
    target = state / pathlib.Path(contents.group(1)).name
    if target.name == "gradle.properties" and contents.group(2) == "main":
        target = state / "main-gradle.properties"
    if method == "PUT":
        text = base64.b64decode(body["content"]).decode("utf-8")
        target.write_text(text, encoding="utf-8")
        found = re.search(r"^minecheck\.version[ \t]*=[ \t]*(\S+)[ \t]*$", text, re.M)
        with log.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps({
                "call": "version write",
                "version": found.group(1) if found else None,
                "token": os.environ.get("GH_TOKEN"),
            }) + "\n")
        sys.stdout.write('{"commit": {"sha": "commit-new"}}\n')
        sys.exit(0)
    if method != "GET":
        die(f"nothing handles {method} {path}")
    data = target.read_bytes()
    if raw:
        sys.stdout.write(data.decode("utf-8"))
        sys.exit(0)
    emit(json.dumps({
        "sha": hashlib.sha1(b"blob %d\x00" % len(data) + data).hexdigest(),
        "content": base64.b64encode(data).decode(),
        "encoding": "base64",
    }), jq)
    sys.exit(0)

die(f"nothing handles {method} {path}")
STUB

cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
# The read-only git questions the prepare step asks, answered without a repository: the development
# branch exists, `v4.0.1` is the last release, the tag for the planned version does not exist, and
# the branch has commits since that release.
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

cp /tmp/plan.json "$state/plan-before.json" 2> /dev/null || true
out=$(cd "$work" && env \
  REPO=acme/widget \
  DRY_RUN=false \
  FAKE_ISSUES='[{"number": 12, "title": "x", "labels": [{"name": "Enhancement/major"}]}]' \
  GH_TOKEN=stub-default-token \
  APP_TOKEN=stub-app-token \
  FAKE_STATE="$state" \
  PATH="$work/bin:$PATH" \
  python3 "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"

if (( status != 0 )); then
  echo "::error::the prepare step exited $status; a major bump of v4.0.1 with the tree declaring 6.0.0 should release 5.0.0" >&2
  exit 1
fi

python3 - "$state" "$work/out.log" <<'PY'
import json
import pathlib
import re
import sys

state = pathlib.Path(sys.argv[1])
problems = []

calls = [json.loads(line) for line in (state / "calls.jsonl").read_text().splitlines() if line.strip()]
writes = [call for call in calls if call["call"] == "version write"]
versions = [write["version"] for write in writes]
if versions != ["5.0.0"]:
    problems.append(
        f"version writes were {versions}, expected ['5.0.0']: the bump comes from the v4.0.1 tag, "
        "not from the 6.0.0 the tree happens to declare"
    )
for write in writes:
    if write["token"] != "stub-app-token":
        problems.append(
            f"the version write used token {write['token']!r}; only the app token bypasses the "
            "PR-only rule on the branch"
        )

text = (state / "gradle.properties").read_text()
found = re.search(r"^minecheck\.version[ \t]*=[ \t]*(\S+)[ \t]*$", text, re.M)
final = found.group(1) if found else None
if final != "5.0.0":
    problems.append(f"the branch ends at version {final!r}, not the 5.0.0 a major bump of v4.0.1 releases")

creates = [call for call in calls if call["call"] == "pr create"]
if len(creates) != 1:
    problems.append(f"opened {len(creates)} promotion pull requests, expected 1")
elif "--draft" not in creates[0]["args"]:
    problems.append(
        "the promotion was not opened as a draft, so marking it ready cannot be what starts its suite"
    )

readies = [call for call in calls if call["call"] == "pr ready"]
if len(readies) != 1:
    problems.append(f"marked the promotion ready {len(readies)} time(s), expected once")
elif readies[0]["token"] != "stub-app-token":
    problems.append(
        f"`pr ready` used token {readies[0]['token']!r}; a default-token event starts no run, "
        "which is what left the promotion with no checks"
    )
elif "--undo" in readies[0]["args"]:
    problems.append("`pr ready` was called with --undo; a fresh draft is already a draft")

plan = json.loads(pathlib.Path("/tmp/plan.json").read_text())
for field, want in (("version", "5.0.0"), ("tag", "v5.0.0"), ("current", "4.0.1")):
    if plan.get(field) != want:
        problems.append(f"plan {field} is {plan.get(field)!r}, expected {want!r}")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
print("bump ok: v4.0.1 + major = 5.0.0, promotion opened as a draft and marked ready by the app")
PY

# A dispatch of a promotion that already has its suite must leave it running: marking it ready a
# second time cancels the matrix in flight and starts the same two-hour suite over again.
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
  PATH="$work/bin:$PATH" \
  python3 "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::re-dispatching an existing promotion exited $status" >&2
  exit 1
fi

python3 - "$state" <<'PY'
import json
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
problems = []

calls = [json.loads(line) for line in (state / "calls.jsonl").read_text().splitlines() if line.strip()]
if [call for call in calls if call["call"] == "pr ready"]:
    problems.append(
        "a promotion that already reports checks was marked ready again; that cancels the suite "
        "it is in the middle of and restarts it"
    )
edits = [call for call in calls if call["call"] == "pr edit"]
if len(edits) != 1:
    problems.append(f"edited the existing promotion {len(edits)} time(s), expected once")
elif "Release v5.0.0" not in edits[0]["args"]:
    problems.append(f"the existing promotion was not retitled to v5.0.0: {edits[0]['args']}")
if [call for call in calls if call["call"] == "pr create"]:
    problems.append("opened a second promotion while one was already open")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
print("re-dispatch ok: the running suite is left alone and the promotion is retitled")
PY

# A run that merged the promotion and died before tagging leaves `main` declaring the version with
# no tag. Dispatching again then has nothing to promote: a fresh `development` -> `main` pull
# request would carry a tree `main` already has and start a two-hour matrix over no change. The
# release resumes at the build instead, so no promotion and no version write may happen.
printf 'minecheck.version=5.0.0\n' > "$state/gradle.properties"
printf 'minecheck.version=5.0.0\n' > "$state/main-gradle.properties"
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
  PATH="$work/bin:$PATH" \
  python3 "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::a dispatch onto a main that already declares the version exited $status" >&2
  exit 1
fi

python3 - "$state" <<'PY'
import json
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
problems = []

calls = [json.loads(line) for line in (state / "calls.jsonl").read_text().splitlines() if line.strip()]
if [call for call in calls if call["call"] == "pr create"]:
    problems.append(
        "opened a promotion for a release `main` already carries; that promotion changes nothing "
        "and its matrix runs for two hours over an empty diff"
    )
if [call for call in calls if call["call"] == "version write"]:
    problems.append("wrote the version again on a release whose promotion already merged")

plan = json.loads(pathlib.Path("/tmp/plan.json").read_text())
if plan.get("pr") is not None:
    problems.append(f"plan carries promotion {plan.get('pr')!r}; a resumed release has none")
for field, want in (("version", "5.0.0"), ("tag", "v5.0.0")):
    if plan.get(field) != want:
        problems.append(f"plan {field} is {plan.get(field)!r}, expected {want!r}")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
print("resume ok: a release that stopped before its tag goes straight on to build, tag and publish")
PY

# A release that pushed its tag and then died publishing (the 5.0.0 release did, on an upload rate
# limit) leaves the tag with no release. Dispatching again must resume publishing rather than stop
# on "tag already exists" - otherwise the only way forward is deleting a tag by hand.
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
  PATH="$work/bin:$PATH" \
  python3 "$prepare" 2>&1)
status=$?
printf '%s\n' "$out"
if (( status != 0 )); then
  echo "::error::a dispatch onto a tag with no release exited $status" >&2
  exit 1
fi

python3 - "$state" <<'PY'
import json
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
problems = []

calls = [json.loads(line) for line in (state / "calls.jsonl").read_text().splitlines() if line.strip()]
if [call for call in calls if call["call"] == "pr create"]:
    problems.append("opened a promotion for a version main already carries")
if [call for call in calls if call["call"] == "version write"]:
    problems.append("wrote the version again on a release that is already tagged")

plan = json.loads(pathlib.Path("/tmp/plan.json").read_text())
if plan.get("version") != "5.0.0" or plan.get("tag") != "v5.0.0":
    problems.append(f"plan is {plan.get('version')!r}/{plan.get('tag')!r}, expected 5.0.0/v5.0.0")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
print("tagged ok: a tag with no release resumes publishing instead of colliding")
PY

# ── The bump comes from the labels the issues carry, not from a dispatch input ─────────────────
#
# A release with a choice of patch/minor/major asks the person dispatching to remember what merged.
# The issues already say it: `Enhancement/major` or `Bug/major` is major, a new capability that only
# adds to the API is minor, and bugs alone are a patch. An issue carrying none of the four is a
# release that cannot be numbered, so the dispatch refuses and names it.
printf 'minecheck.version=4.0.1\n' > "$state/main-gradle.properties"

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
    PATH="$work/bin:$PATH" \
    python3 "$prepare" 2>&1)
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
    PATH="$work/bin:$PATH" \
    python3 "$prepare" 2>&1)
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

fail=0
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

# A `docs` issue touches no Minecraft version, so nothing a script can call changes: it needs no
# label, decides no number, and a release that would ship nothing else has nothing to release.
refuse_case "a docs-only release" \
  '[{"number": 12, "title": "x", "labels": [{"name": "unaddressed"}], "body": "### Affected Minecraft versions\n\ndocs"}]' \
  'ships a change' || fail=1
bump_case "a docs issue beside a bug fix" \
  '[{"number": 12, "title": "x", "labels": [{"name": "unaddressed"}], "body": "### Affected Minecraft versions\n\ndocs"},{"number": 13, "title": "y", "labels": [{"name": "Bug/minor"}], "body": "### Affected Minecraft versions\n\n1.19.2"}]' \
  4.0.2 patch || fail=1

# The promotion lists what it ships, which is the shipping issues and not the docs one riding along.
shipped=$(jq -c '[.issues[].number]' /tmp/plan.json 2>/dev/null || true)
if [[ "$shipped" != '[13]' ]]; then
  echo "::error::the plan carries $shipped as the shipped issues, expected [13]: a docs issue decides nothing" >&2
  fail=1
fi

if (( fail )); then
  exit 1
fi
echo "bump ok: the four labels decide patch, minor and major; an untagged release is refused"
