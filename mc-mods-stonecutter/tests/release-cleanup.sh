#!/usr/bin/env bash
# Pins the release workflow's failure cleanup: a failed run leaves the next dispatch a clean,
# resumable state instead of an open promotion pull request, an unpromoted version bump, or a
# tag/draft release from a publish that died. It also pins that publishing is unattended and only
# marks the release published after every other publish step succeeded.
#
# The cleanup step is extracted from release.yml rather than copied. `gh` is a stub backed by files
# in the state directory, and the tests run the four states a failure can leave behind.
#
#   bash mc-mods-stonecutter/tests/release-cleanup.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

cleanup=$work/cleanup.py
awk '
  /name: Resolve the partial release$/ { step = 1 }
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
' "$workflow" > "$cleanup"

if [[ ! -s "$cleanup" ]]; then
  echo "::error::$workflow: could not extract the cleanup step" >&2
  exit 1
fi
python3 -m py_compile "$cleanup" || {
  echo "::error::$workflow: the cleanup step's Python does not compile once extracted" >&2
  exit 1
}

# Publishing must not stop on an environment approval button, and the release must only become
# published after the Gradle publish step had its chance to fail into a cleanup.
if grep -qF 'environment: release' "$workflow"; then
  echo "::error::$workflow: the publish job still names the release approval environment" >&2
  exit 1
fi
publish_line=$(grep -nF './gradlew publish --no-daemon --console=plain' "$workflow" | cut -d: -f1 | head -1)
finalize_line=$(grep -nF 'gh release edit "$TAG" --repo "$REPO" --draft=false' "$workflow" | cut -d: -f1 | head -1)
if [[ -z "$publish_line" || -z "$finalize_line" || "$finalize_line" -lt "$publish_line" ]]; then
  echo "::error::$workflow: the release is marked published before the Gradle publish step finishes" >&2
  exit 1
fi

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env python3
"""A stand-in for `gh` that answers the cleanup step's API calls from FAKE_STATE.

The state is deliberately small: the two branch version files, the changelog, the open promotion
pull request list, the open fixed-in-dev issue list, the release state and whether the tag exists.
Every call and the token it used are logged to calls.jsonl so the test can assert on the effects.
"""
import base64
import hashlib
import json
import os
import pathlib
import re
import sys

state = pathlib.Path(os.environ["FAKE_STATE"])
log = state / "calls.jsonl"

argv = sys.argv[1:]
if not argv:
    sys.exit("stub gh: no arguments")
mode = argv.pop(0)


def record(args, extra=None):
    entry = {"mode": mode, "args": args, "token": os.environ.get("GH_TOKEN")}
    if extra:
        entry.update(extra)
    with log.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry) + "\n")


def sha(data):
    return hashlib.sha1(b"blob %d\x00" % len(data) + data).hexdigest()


def read_json(path, default):
    return json.loads(path.read_text()) if path.exists() else default


if mode == "release":
    command = argv[0] if argv else ""
    tag = argv[1] if len(argv) > 1 else ""
    release = read_json(state / "release.json", {"state": "none"})
    if command == "view":
        if release["state"] == "none":
            sys.stderr.write("release not found\n")
            sys.exit(1)
        sys.stdout.write(json.dumps({
            "isDraft": release["state"] == "draft",
            "tagName": tag,
        }) + "\n")
        record(argv)
        sys.exit(0)
    if command == "delete":
        if release["state"] != "draft":
            sys.exit("stub gh: deleting a non-draft release")
        (state / "release.json").write_text('{"state":"none"}\n')
        record(argv)
        sys.exit(0)
    sys.exit(f"stub gh: unsupported release command {command!r}")

if mode == "pr":
    command = argv[0] if argv else ""
    if command == "list":
        sys.stdout.write(json.dumps(read_json(state / "open-prs.json", [])) + "\n")
        record(argv)
        sys.exit(0)
    if command == "close":
        number = int(argv[1])
        prs = [pr for pr in read_json(state / "open-prs.json", []) if pr["number"] != number]
        (state / "open-prs.json").write_text(json.dumps(prs) + "\n")
        record(argv)
        sys.exit(0)
    sys.exit(f"stub gh: unsupported pr command {command!r}")

if mode == "issue":
    command = argv[0] if argv else ""
    if command == "list":
        issues = [{"number": n} for n in read_json(state / "issues.json", [])]
        sys.stdout.write(json.dumps(issues) + "\n")
        record(argv)
        sys.exit(0)
    if command in ("edit", "close"):
        number = int(argv[1])
        issues = [n for n in read_json(state / "issues.json", []) if n != number]
        (state / "issues.json").write_text(json.dumps(issues) + "\n")
        record(argv)
        sys.exit(0)
    sys.exit(f"stub gh: unsupported issue command {command!r}")

if mode == "label":
    record(argv)
    sys.exit(0)

if mode != "api":
    sys.exit(f"stub gh: unsupported command {mode!r}")

method = "GET"
path = None
body = None
raw = False
form = {}
i = 0
while i < len(argv):
    arg = argv[i]
    if arg in ("-X", "--method"):
        method = argv[i + 1].upper()
        i += 2
    elif arg == "-H":
        raw = "vnd.github.raw" in argv[i + 1]
        i += 2
    elif arg == "--input":
        body = json.loads(pathlib.Path(argv[i + 1]).read_text())
        i += 2
    elif arg == "-f":
        key, _, value = argv[i + 1].partition("=")
        form[key] = value
        i += 2
    elif arg.startswith("-"):
        i += 1
    else:
        path = path or arg
        i += 1

if path is None:
    sys.exit("stub gh: no API path")

contents = re.fullmatch(r"repos/[^/]+/[^/]+/contents/([^?]+)(?:\?ref=([^&]*))?", path)
if contents:
    name = pathlib.Path(contents.group(1)).name
    ref = contents.group(2)
    if name == "gradle.properties":
        target = state / ("main-gradle.properties" if ref == "main" else "gradle.properties")
    elif name == "CHANGELOG.md":
        target = state / "CHANGELOG.md"
    else:
        sys.exit(f"stub gh: unsupported content path {path}")
    if method == "PUT":
        text = base64.b64decode(body["content"]).decode("utf-8")
        target.write_text(text, encoding="utf-8")
        found = re.search(r"^minecheck\.version[ \t]*=[ \t]*(\S+)[ \t]*$", text, re.M)
        record(argv, {
            "path": name,
            "version": found.group(1) if found else None,
            "message": body.get("message"),
            "content": text,
        })
        sys.stdout.write('{"commit": {"sha": "new"}}\n')
        sys.exit(0)
    if method != "GET":
        sys.exit(f"stub gh: unsupported method {method} {path}")
    if not target.exists():
        sys.stderr.write("Not Found (HTTP 404)\n")
        sys.exit(1)
    data = target.read_bytes()
    record(argv)
    if raw:
        sys.stdout.write(data.decode("utf-8"))
        sys.exit(0)
    sys.stdout.write(json.dumps({
        "sha": sha(data),
        "content": base64.b64encode(data).decode(),
        "encoding": "base64",
    }) + "\n")
    sys.exit(0)

tag_ref = re.fullmatch(r"repos/[^/]+/[^/]+/git/refs?/tags/([^/]+)", path)
if tag_ref:
    tag = tag_ref.group(1)
    tags = read_json(state / "tags.json", [])
    if method == "DELETE":
        if tag in tags:
            tags = [t for t in tags if t != tag]
            (state / "tags.json").write_text(json.dumps(tags) + "\n")
            record(argv)
            sys.exit(0)
        sys.stderr.write("Not Found (HTTP 404)\n")
        sys.exit(1)
    if method == "GET":
        if tag in tags:
            record(argv)
            sys.stdout.write('{"ref": "refs/tags/%s"}\n' % tag)
            sys.exit(0)
        sys.stderr.write("Not Found (HTTP 404)\n")
        sys.exit(1)

comment = re.fullmatch(r"repos/[^/]+/[^/]+/issues/(\d+)/comments\?per_page=100", path)
if comment and method == "GET":
    issue = int(comment.group(1))
    comments = read_json(state / "comments.json", {}).get(str(issue), [])
    record(argv)
    sys.stdout.write(json.dumps(comments) + "\n")
    sys.exit(0)

comment = re.fullmatch(r"repos/[^/]+/[^/]+/issues/(\d+)/comments", path)
if comment and method == "POST":
    issue = int(comment.group(1))
    comments = read_json(state / "comments.json", {})
    comments.setdefault(str(issue), []).append({"body": form.get("body", "")})
    (state / "comments.json").write_text(json.dumps(comments) + "\n")
    record(argv, {"body": form.get("body", "")})
    sys.stdout.write('{"id": 1}\n')
    sys.exit(0)

sys.exit(f"stub gh: nothing handles {method} {path}")
STUB
chmod +x "$work/bin/gh"

python3 - "$state" "$work" "$cleanup" <<'PY'
import json
import os
import pathlib
import subprocess
import sys

state = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])
cleanup = sys.argv[3]

base = {
    "gradle.properties": "minecheck.version=1.0.0\n",
    "main-gradle.properties": "minecheck.version=1.0.0\n",
    "CHANGELOG.md": "# Changelog\n\n<!--\nPending notes.\n-->\n",
    "open-prs.json": "[]\n",
    "issues.json": "[]\n",
    "release.json": '{"state":"none"}\n',
    "tags.json": "[]\n",
    "comments.json": "{}\n",
}


case_failures = []


def run_case(name, changes, plan):
    values = dict(base)
    values.update(changes)
    for filename, text in values.items():
        (state / filename).write_text(text, encoding="utf-8")
    calls = state / "calls.jsonl"
    calls.write_text("", encoding="utf-8")
    environment = dict(os.environ)
    environment.update({
        "REPO": "acme/widget",
        "GH_TOKEN": "stub-default-token",
        "APP_TOKEN": "stub-app-token",
        "PLAN": plan,
        "FAKE_STATE": str(state),
        "PATH": f"{work}/bin:{environment.get('PATH', '')}",
    })
    done = subprocess.run(
        [sys.executable, cleanup], text=True, capture_output=True, env=environment
    )
    if done.returncode != 0:
        case_failures.append(name)
        print(f"FAIL {name}: cleanup exited {done.returncode}")
        print(done.stdout)
        print(done.stderr)
        return None
    records = [
        json.loads(line)
        for line in calls.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    return records


def mode_calls(records, mode, command=None):
    found = [record for record in records if record["mode"] == mode]
    if command is not None:
        found = [record for record in found if record["args"] and record["args"][0] == command]
    return found


problems = []

records = run_case(
    "unmerged promotion",
    {
        "gradle.properties": "minecheck.version=1.1.0\n",
        "main-gradle.properties": "minecheck.version=1.0.0\n",
        "open-prs.json": '[{"number": 7}]\n',
    },
    '',
)
if records is not None:
    if len(mode_calls(records, "pr", "close")) != 1:
        problems.append("unmerged promotion: the open promotion PR was not closed")
    if (state / "gradle.properties").read_text() != "minecheck.version=1.0.0\n":
        problems.append("unmerged promotion: development's version was not put back to 1.0.0")
    version_writes = [
        record for record in records
        if record["mode"] == "api" and record.get("path") == "gradle.properties"
    ]
    if any(record.get("token") != "stub-app-token" for record in version_writes):
        problems.append("unmerged promotion: the version restore did not use the app token")
    if mode_calls(records, "release", "delete") or mode_calls(records, "api", "DELETE"):
        problems.append("unmerged promotion: cleanup deleted a release or tag that did not exist")

records = run_case(
    "merged packaging failure",
    {
        "gradle.properties": "minecheck.version=1.1.0\n",
        "main-gradle.properties": "minecheck.version=1.1.0\n",
    },
    '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}',
)
if records is not None:
    if any(
        record["mode"] == "api" and record.get("path") == "gradle.properties"
        for record in records
    ):
        problems.append("merged packaging failure: cleanup rewrote the promoted version")
    if mode_calls(records, "release", "delete") or mode_calls(records, "pr", "close"):
        problems.append("merged packaging failure: cleanup removed state that was not there")

records = run_case(
    "failed publish draft",
    {
        "gradle.properties": "minecheck.version=1.1.0\n",
        "main-gradle.properties": "minecheck.version=1.1.0\n",
        "release.json": '{"state":"draft"}\n',
        "tags.json": '["v1.1.0"]\n',
    },
    '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}',
)
if records is not None:
    if len(mode_calls(records, "release", "delete")) != 1:
        problems.append("failed publish draft: cleanup did not delete the draft release")
    if (state / "tags.json").read_text().strip() != "[]":
        problems.append("failed publish draft: cleanup did not delete the pushed tag")
    if any(
        record["mode"] == "api" and record.get("path") == "gradle.properties"
        for record in records
    ):
        problems.append("failed publish draft: cleanup reverted the promoted version")

records = run_case(
    "published close-issues failure",
    {
        "gradle.properties": "minecheck.version=1.1.0\n",
        "main-gradle.properties": "minecheck.version=1.1.0\n",
        "release.json": '{"state":"published"}\n',
        "tags.json": '["v1.1.0"]\n',
        "issues.json": "[12]\n",
        "CHANGELOG.md": (
            "# Changelog\n\n<!--\nPending notes.\n-->\n\n## Added\n- A new thing.\n"
        ),
    },
    '{"version":"1.1.0","tag":"v1.1.0","current":"1.0.0"}',
)
if records is not None:
    if mode_calls(records, "release", "delete"):
        problems.append("published release: cleanup deleted a release that had published")
    if mode_calls(records, "api", "DELETE"):
        problems.append("published release: cleanup deleted a published tag")
    if mode_calls(records, "issue", "close") == []:
        problems.append("published release: cleanup did not close the shipped fixed-in-dev issue")
    comments = json.loads((state / "comments.json").read_text())
    if not any("v1.1.0" in comment["body"] for comment in comments.get("12", [])):
        problems.append("published release: no shipped marker was posted on the issue")
    changelog = (state / "CHANGELOG.md").read_text()
    if "A new thing" in changelog or not changelog.startswith("# Changelog"):
        problems.append("published release: cleanup did not clear the pending changelog notes")
    writes = [
        record for record in records
        if record["mode"] == "api"
        and record.get("path") in ("gradle.properties", "CHANGELOG.md")
    ]
    if any(record.get("token") != "stub-app-token" for record in writes):
        problems.append("published release: cleanup wrote without the app token")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
if problems or case_failures:
    sys.exit(1)
print("cleanup ok: failed runs resolve to a clean, resumable state")
PY
