#!/usr/bin/env bash
# Pins the changelog reset after a release: the pending notes belong in the GitHub Release, so the
# development branch starts from the header again for the next release. The workflow used to say
# this happened, but the stonecutter release loop had no step that actually cleared the file; its
# version-branches sibling did.
#
# The step is extracted from release.yml rather than copied. `gh` is a stub whose contents API is a
# file in the state directory, so the test checks the exact bytes written to development, the commit
# message, the branch, the app token, and that a second run leaves the already-clear file alone.
#
#   bash mc-mods-stonecutter/tests/release-changelog.sh
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(dirname "$here")
workflow=$root/templates/.github/workflows/release.yml

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
state=$work/state
mkdir -p "$state" "$work/bin"

# extract <step name> <destination>
extract() {
  awk -v want="$1" '
    $0 ~ "^ *- name: " want "$" { found = 1 }
    found && !grab && /^ *run: \|$/ { grab = 1; next }
    grab {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^ */)
      if (bodyindent == "") { bodyindent = RLENGTH }
      if (RLENGTH < bodyindent) { exit }
      print substr($0, bodyindent + 1)
    }
  ' "$workflow" > "$2"
}

clearstep=$work/clear.sh
extract "Clear the pending release notes" "$clearstep"
if [[ ! -s "$clearstep" ]]; then
  echo "::error::$workflow: could not extract the changelog reset step" >&2
  exit 1
fi

cat > "$state/CHANGELOG.md" <<'EOF'
# Changelog

<!--
Pending release notes. Write the entries for the *next* release below this comment.
-->

## Added
- A new thing.
EOF

cat > "$work/expected.md" <<'EOF'
# Changelog

<!--
Pending release notes. Write the entries for the *next* release below this comment.
-->
EOF

: > "$state/writes.jsonl"

cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env python3
"""A stand-in for `gh` that answers only what release.yml's reset step asks.

The contents API is a file in FAKE_STATE. Every PUT is appended to writes.jsonl with the commit
message, branch and token, which is what lets the test assert on the reset itself rather than only
on the final file.
"""
import base64
import hashlib
import json
import os
import pathlib
import re
import sys

state = pathlib.Path(os.environ["FAKE_STATE"])
log = state / "writes.jsonl"

argv = sys.argv[1:]
if not argv:
    sys.exit("stub gh: no arguments")
mode = argv.pop(0)
if mode != "api":
    sys.exit(f"stub gh: unsupported command {mode!r}")

method = "GET"
path = None
body = None
i = 0
while i < len(argv):
    arg = argv[i]
    if arg in ("-X", "--method"):
        method = argv[i + 1].upper()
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
    sys.exit("stub gh: no API path")

contents = re.fullmatch(r"repos/[^/]+/[^/]+/contents/([^?]+)(?:\?ref=.*)?", path)
if not contents:
    sys.exit(f"stub gh: unsupported API path {path!r}")

target = state / pathlib.Path(contents.group(1)).name
if method == "PUT":
    text = base64.b64decode(body["content"]).decode("utf-8")
    current = target.read_bytes() if target.is_file() else b""
    wanted = hashlib.sha1(b"blob %d\x00" % len(current) + current).hexdigest()
    if body.get("sha") != wanted:
        sys.exit(f"{target.name}: sha does not match the file (HTTP 409)")
    target.write_text(text, encoding="utf-8")
    with log.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps({
            "message": body.get("message"),
            "branch": body.get("branch"),
            "content": text,
            "token": os.environ.get("GH_TOKEN"),
        }) + "\n")
    sys.stdout.write('{"commit": {"sha": "new"}}\n')
    sys.exit(0)

if method != "GET":
    sys.exit(f"stub gh: nothing handles {method} {path}")
if not target.is_file():
    sys.exit("Not Found (HTTP 404)")
data = target.read_bytes()
sys.stdout.write(json.dumps({
    "sha": hashlib.sha1(b"blob %d\x00" % len(data) + data).hexdigest(),
    "content": base64.b64encode(data).decode(),
    "encoding": "base64",
}) + "\n")
STUB
chmod +x "$work/bin/gh"

fail=0
run_clear() {
  local name=$1 status
  : > "$state/writes.jsonl"
  (cd "$work" && env \
    REPO=acme/widget \
    DEV=development \
    PLAN='{"version":"7.0.0","tag":"v7.0.0"}' \
    GH_TOKEN=stub-app-token \
    FAKE_STATE="$state" \
    PATH="$work/bin:$PATH" \
    bash "$clearstep") > "$work/log-$name" 2>&1
  status=$?
  if (( status != 0 )); then
    echo "::error::$name: the reset step exited $status" >&2
    sed 's/^/  /' "$work/log-$name" >&2
    fail=1
  fi
}

run_clear first
if (( fail )); then
  exit 1
fi
if ! diff -u "$work/expected.md" "$state/CHANGELOG.md"; then
  echo "::error::the reset did not leave CHANGELOG.md as the header-only scratchpad" >&2
  fail=1
fi

run_clear second
if (( fail )); then
  exit 1
fi

python3 - "$state" "$work/log-first" "$work/log-second" <<'PY'
import json
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
first_log = pathlib.Path(sys.argv[2]).read_text()
second_log = pathlib.Path(sys.argv[3]).read_text()
problems = []

# Each run clears the log before it starts, so only the second run's writes survive here. The
# content of the first write is asserted by the diff above; read the first run's record from the
# fixture only in the check below.
writes = [json.loads(line) for line in (state / "writes.jsonl").read_text().splitlines() if line.strip()]
if writes:
    problems.append(
        f"a second run over an already-clear changelog wrote {len(writes)} time(s), expected none"
    )
if "changelog already clear" not in second_log:
    problems.append("the already-clear run did not report that the changelog was clear")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
PY
if (( fail )); then
  exit 1
fi

# Re-run the first assertion against a fresh state is unnecessary; the second run's log and the diff
# above already cover the header shape. Check the one write's metadata by replaying from the header.
printf '%s' "$(cat "$work/expected.md")" > "$state/CHANGELOG.md"
printf '\n## Fixed\n- A thing.\n' >> "$state/CHANGELOG.md"
run_clear metadata
if (( fail )); then
  exit 1
fi
python3 - "$state" "$work/log-metadata" "$work/expected.md" <<'PY'
import json
import pathlib
import sys

state = pathlib.Path(sys.argv[1])
log = pathlib.Path(sys.argv[2]).read_text()
expected = pathlib.Path(sys.argv[3]).read_text()
writes = [json.loads(line) for line in (state / "writes.jsonl").read_text().splitlines() if line.strip()]
problems = []

if len(writes) != 1:
    problems.append(f"expected one write, got {len(writes)}: {writes}")
else:
    write = writes[0]
    if write.get("message") != "Clear the release notes after v7.0.0":
        problems.append(f"commit message was {write.get('message')!r}")
    if write.get("branch") != "development":
        problems.append(f"write went to branch {write.get('branch')!r}, expected 'development'")
    if write.get("token") != "stub-app-token":
        problems.append(
            f"write used token {write.get('token')!r}; only the app token bypasses the rule on development"
        )
    if write.get("content") != expected:
        problems.append("the written content does not match the header-only changelog")
if "release notes cleared after v7.0.0" not in log:
    problems.append("the reset did not report the cleared version")

if problems:
    for problem in problems:
        print(f"::error::{problem}")
    sys.exit(1)
print("changelog reset ok: development is left with the header after publish, idempotently")
PY
