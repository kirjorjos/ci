# ci

Shared check types, actions and GitHub hygiene files for my projects, plus the workflow that keeps
them in sync.

Product types live in their own folder. There are three, and they are the whole repository beside
`.github/`:

| Folder | The layout it serves |
|---|---|
| `mc-mods-version-branches/` | a Minecraft mod repository with one branch per version line (`1.19.2/development`, `1.19.2/main`, ...) |
| `mc-mods-stonecutter/` | the same mod built as one Stonecutter tree: every version x loader is a node in `versions.json` |
| `appimages/` | a public fork of an upstream AppImage project that carries custom commits |

A repository opts in by appearing in exactly one product's `consumers.jsonl`; nothing is inherited
implicitly, so one product type's templates can never leak into another's repositories. Each product
is self-contained - templates, check types, labels, consumer list, and the sync script and tests that
apply them - which is what makes adding a fourth one a directory rather than an edit to every other.

Spec: `.notes/shared-ci-repo-spec.md` in the minecheck repo.

## What a consumer gets

| Shared | Lands at | Mechanism |
|---|---|---|
| `<product>/templates/**` | the same relative path | pushed on every commit here |
| `<product>/labels.jsonl` | labels in the repo | `gh label create --force` during the same sync |
| `<product>/types/*` | nothing — actions are called by reference | `uses: kirjorjos/ci/<product>/types/<type>/<action>@<product>/v<n>` |

`<product>/templates/.github/workflows/` is where a consumer's CI actually lives. Every file there
is overwritten on each sync, so a consumer's copy is never the place to make a change:

| File | What it is |
|---|---|
| `minecheck-ci.yml` | the entry workflow: calls `dispatch.yml`, which reads this repository's registry and runs the check types listed for that repository |
| `minecheck-slot.yml` | when the per-version test-slot scheduler runs |
| `pr-validation.yml` | a pull request's matrix: wait for the shared rules verdict, take this version line's slot, run the shared `matrix` type on the head, write the baselines that run confirmed into that same head with `syncScreenshotBaselines`, hand the slot back, and report the `Merge gate` check a ruleset requires. In the stonecutter product the matrix runs the nodes of the versions the pull request's issue names, and a `*/main` promotion runs the whole tree instead of skipping |
| `pr-screenshot-comment.yml` | the mismatch table and its required check, once a validation run finishes |
| `post-merge-screenshot-sync.yml` | the post-merge chore, on a push to `development`: write the merged run's captures into the baseline trees and comment the source issue. It is the fallback for a head the pull request's own run could not write (a fork's) and commits nothing when that run already did it. When that run's manifest has expired it re-derives it instead of warning - the shared node matrix, on the merged head, scoped to the versions the merge touched - and applies the captures from its own run |
| `release.yml` | the release loop: in the stonecutter product it derives patch/minor/major from the shipped issues' labels, bumps `minecheck.version` in `gradle.properties`, opens the `development` -> `main` promotion, waits for the promotion's full-tree suite, merges, tags `v<version>`, builds every node and publishes exactly the staged set (checked against `versions.json` x the metadata's name format), then clears the pending `CHANGELOG.md` notes on `development`; the version-branches copy of the row still releases one `<version>` line at a time |

Nothing under a consumer's `.github/workflows/` is hand-written any more, and a file edited there is
overwritten on the next sync. What used to differ between version lines is now either metadata (the
jar prefix, the variants a line ships, the staging directory) or the registry (which release targets
publish).

A repository that appears in the registry but is not wired for a piece of this — no baselines, no
slot, a different build — says so with `skip` rather than by keeping a divergent copy, and its type
list decides the rest. No consumer needs either today: Minecheck takes the whole product, and
RegistryExtractor lists `issues`, `rules`, `build` and `lifecycle` and gets exactly those entry
points. MineCam was the `skip` case until it was retired — its camera now ships inside Minecheck —
so it is no longer a consumer at all.

One case is decided by the dispatcher rather than the entry file: a pull request whose base is a
`<version>/main` line is a **promotion**, and it resolves to no types. Its tests already ran on the
development line, the release job guarantees the three facts that make it legitimate, and `main`
validates again on its post-merge push. The run still appears, with one `resolve` job and a notice
saying why, so a promotion PR shows no matrix and nothing can sit on it until it expires.

### Pull request shape

`rules` is the one type that runs on `pull_request_target` instead of `pull_request`. It judges
`<version>/development` (source must be `<version>/development-issue-<n>` of the same version),
`<version>/main` (release job only) and everything else (a plain contribution: any source, forks
included). An invalid pull request is commented on, closed and failed; a loader dropped from the
metadata file is announced; a merged development pull request records `Fixed in <version>` on its
issue.

It needs that trigger because it writes: a fork's `pull_request` token is read-only, so those
comments and closes would silently fail. It never checks the pull request out - the loader lists it
compares are read through the contents API at the base and head SHAs - so the write token never
meets PR content. The type is gated to this one event, so nothing runs twice per push.

## Consumer configuration

`.github/metadata.json` in the consumer is the only configuration any shared workflow reads. Nothing
above carries a repository name, a loader list, a path or a Gradle property: those come from this
file or from the layout the product already assumes.

| Key | Read by | Meaning |
|---|---|---|
| `loaders` | `matrix` plan, `rules` | loader ids, `[a-z0-9][a-z0-9-]*`; one test job and one `tests/baselines/<id>/` tree each |
| `build.jdk` | `matrix` | JDK the line builds with; default `17` |
| `build.checkTask` | `matrix` | Gradle task covering formatting plus the plugin's own tests; default `checkModule` |
| `release` | the consumer's `release.yml`, `release-assets` | jar prefix, name format, variants (`-deobf`) and staging directory |
| `setup` | `lifecycle`, `screenshots` | shell commands run, in order, before the leg's task; for packages a line needs beyond the shared image |

Every key is optional apart from `loaders`, and each default reproduces what the workflow ran
before the key existed, so a line that declares none of them behaves exactly as it did. The release
loop reads `release.prefix`, `release.variants` and `release.artifactsDir` to decide which jars must
be staged and which names belong to the tag: a line that ships one jar and a line that ships a
`-deobf` twin run the same check.

## Registry

Each product's `<product>/consumers.jsonl` lists the repositories that take it, one object per line:

```jsonl
{"repo":"kirjorjos/Minecheck","types":["screenshots","lifecycle","release/gh"]}
```

- `repo` — `owner/name`. A repository appears in one product's list only; the folder it is in is the
  product it takes.
- `types` — check types for this repository, read by the dispatcher and by the consumer's own
  workflows. May be empty: templates still sync.
- `skip` — optional list of template paths this repository does not want, given as the path under
  `templates/` (`.github/workflows/release.yml`). Only the files no type implies have to be named here;
  everything else follows from `types` and [`templates.jsonl`](#which-templates-a-consumer-gets).
- `remove` — optional list of repository paths to delete from every version line on each sync. This
  is how a retired workflow leaves `*/main`: that branch takes no ordinary pull request, so the only
  thing that can take a file away from it is a write carrying the app's bypass. Absent is the steady
  state, so a second sync deletes nothing.

A release target is a type like any other, `release/<target>`: `release/gh` today, `release/cf` and
`release/modrinth` when those are wired. The consumer's own release workflow reads the targets out of
this list, and the type owns `release.yml` in `templates.jsonl`, so a repository that lists no
`release/*` type never receives the release loop, and one that lists two publishes to both without a
second workflow.

### Which templates a consumer gets

`<product>/templates.jsonl` says which check type owns a template, one object per line:

```jsonl
{"path":".github/workflows/post-merge-screenshot-sync.yml","types":["screenshots"]}
```

- Absent from the file — the template belongs to no type and ships to every consumer.
- `"types": ["screenshots"]` — ships only to a consumer whose `types` include `screenshots`.
- `"types": []` — ships nowhere: no type implies it, so no consumer installs it.

`skip` still wins over both, so a repository can refuse a file that one of its types would
otherwise bring. The point is that a consumer no longer has to enumerate the templates of the types
it omits, which is where a stale `skip` entry used to come from.

`<product>/tests/template-sets.sh` pins the resulting set for that product's consumers against
`<product>/tests/template-sets.tsv`. A template that starts or stops reaching a repository has to be
recorded there - `bash <product>/tests/template-sets.sh --update` - and reviewed with the change that
caused it; the test fails otherwise, and it runs on every pull request.

`<product>/tests/sync-loop.sh` covers the other half by running that product's sync against a stub
`gh`: which templates become blobs, what each branch's tree adds and deletes, and the commit it
writes. A loop that installs nothing reports "already matches this commit", so the sets alone cannot
catch it.

The sync targets **every version line** — each `<version>/main` and `<version>/development`, plus
the repository's default branch. A workflow file only triggers on a branch that carries it (a push
runs the file on the pushed branch, a pull request runs its base branch's copy), so writing only the
default branch would leave every older Minecraft line with no shared checks at all.

## Check types

| Type | Trigger | Actions |
|---|---|---|
| `screenshots` | pull request | `run`, `diff`, `comment`, `chore` |
| `lifecycle` | pull request | `run` (one matrix leg per loader) |
| `scripts` | pull request | `audit` |
| `issues` | issue and issue-comment events | `version-check`, `confirm-version` |
| `rules` | pull request, on `pull_request_target` | `check` |
| `matrix` | not dispatched: called by a consumer's validation workflow, after its test slot | none — the type is a multi-job workflow, not an action |
| `node-matrix` | not dispatched: the `matrix` type one product over, one job per node | none — a multi-job workflow, not an action |
| `node-suites` | label-gated pull request, plus manual dispatch | none — the whole-tree sweep is a workflow, not an action |
| `node-screenshots` | not dispatched: owns a tree's slot, mismatch table and post-merge chore | none — those three trigger themselves |
| `release-assets` | release workflows, by reference | `check` |
| `slot` | not dispatched: called by a consumer's own jobs, plus the synced scheduler | `run` (`take`, `take-chore`, `release`, `event`) |

`matrix` is not dispatched either, for the opposite reason: it is the expensive half of a pull
request, and it has to run inside a run that already holds that version line's test slot. A
dispatched copy would be a second, unslotted writer on the same line — which is what the slot exists
to prevent. The caller is the type's template, so listing `matrix` in `types` brings both.

`release-assets` is not dispatched: it asserts a staged release set, so it belongs in a release job,
not on a PR. Call it directly:

```yaml
- uses: kirjorjos/ci/mc-mods-version-branches/types/release-assets/check@mc-mods-version-branches/v4
  with:
    minecraft-version: "1.19.2"
    version: "2.0.0"
    prefix: "MineCheck-"
```

### The test slot

One expensive run at a time per Minecraft version line. The queue is an orphan branch
`ci-queue/<version>` **in the consumer repository**, holding a single `queue.json`; every write is a
read-modify-write whose `git push` is the compare-and-swap, so a lost race retries instead of losing
an entry.

Ordering is `(tier, seq)`: the post-merge chore and a release hold at `-1`, same-repo pull requests
at `0`, forks at `1`. A fork is promoted after 45 minutes or three same-repo grants, so a busy day
cannot starve it. A grant carries a 90-minute lease, and the synced scheduler reclaims a holder
whose run died without releasing — and, after five minutes, a grant with no queued or running run
left behind it: a run can end between taking the grant and its `release` job, and the lease would
then hold a line for nobody.

A consumer wires two things:

1. The synced `minecheck-slot.yml` runs the scheduler on pull-request close, push to
   `*/development`, a ten-minute cron, and manual dispatch.
2. Its own matrix calls `slot/run` with `mode: take` before the work and `mode: release` after it
   (`if: always()`), because the required context has to be reported by the pull request's own run —
   a dispatched run's checks attach to the default branch and could never satisfy it.

```yaml
- uses: kirjorjos/ci/mc-mods-version-branches/types/slot/run@mc-mods-version-branches/v4
  env:
    GH_TOKEN: ${{ steps.app.outputs.token }}
  with:
    mode: take
    pr: ${{ github.event.pull_request.number }}
    sha: ${{ github.event.pull_request.head.sha }}
    target: ${{ github.event.pull_request.base.ref }}
    fork: ${{ github.event.pull_request.head.repo.full_name != github.repository }}
```

### Issue events

The generated entry workflow also triggers on `issues` and `issue_comment`, which is what the
`issues` type needs. Every type workflow gates itself on the event that produced it, because the
dispatcher runs on all of them: `screenshots`, `lifecycle` and `scripts` only start on a
`pull_request` or a `push`, `issues` only on its own events. Adding a type means deciding that gate.

`issues/version-check` validates the affected-version field against the repository's
`<version>/development` branches, applies `versions/<mc>`, and closes an issue naming a line that
does not exist. It also applies `unaddressed` on `opened`, so the tag means "nothing has happened
to this issue yet".

`issues/confirm-version` labels an issue when a **collaborator** comments `Confirmed in <version>`
(comma-separated for several). The association is read from the event payload, so it needs no extra
API scope and a stranger's comment is ignored without a lookup. A version with no development
branch is skipped and reported in the step summary rather than labelled. Either action clears
`unaddressed`, because CI has now said something about the issue.

### Issue lifecycle labels

Three labels record where an issue is. Each one is applied by an event, never inferred from the
branch list, so an issue says what has actually happened to it:

| Label | Applied | Taken off |
|---|---|---|
| `unaddressed` | the issue opens (`version-check`) | a push to a branch named `development-issue-<n>`, a pull request for it opening, CI commenting, or the issue closing |
| `fixed-in-dev` | that pull request merges into `development` (`issue-labels`) | the release that carries the fix to `main` |
| `resolved` | that release closes the issue (`release.yml`) | never - a shipped fix stays shipped |

`issue-labels` is the type behind the first two. It reads the issue numbers out of the branch name
(`development-issue-42+57`) and out of the pull request body's `Fixes`/`Closes`/`Resolves`
keywords, and warns rather than writes when a number names a pull request or nothing at all. The
branch case rides the entry workflow's `push` patterns (`development-issue-*`), not a `create`
trigger: these repositories get no `create` runs at all - a new branch and a new tag both produced
zero - while the first push to a work branch is the same moment and does run.

The third belongs to `release.yml` rather than to a type: a promotion into `main` is answered by the
dispatcher with no types at all, and the release is the one step that knows which tag carried the
fix. It closes every open issue marked `fixed-in-dev`, swaps the tag for `resolved`, and comments
the version it shipped in, so the labels are the record of what a release carried.

### What an issue ships as

Four labels say how big a change is, and they are chosen by hand - nothing applies them. They are
the only input a release's number has, which is why nothing else may stand in for one:

| Label | Means | An unchanged script, after updating |
|---|---|---|
| `Enhancement/major` | a change to what a script can rely on | breaks |
| `Bug/major` | a bug whose fix changes what a script can rely on | breaks |
| `Enhancement/minor` | a new API or capability; nothing existing changes | keeps working, gains the new call |
| `Bug/minor` | broken behaviour fixed | keeps working |

A `development` pull request has to close issues that all carry one of them: `pr-validation` reads
the numbers out of the branch (or the body, for a branch that names none) and fails the required
`Merge gate` while any issue has none. The pull request is not closed for it - nothing merges until
it says how big it is - and the failure says to label the issue and re-run, because a label on the
issue starts no run of the pull request's own.

The release derives its number the same way, from the open `fixed-in-dev` issues: **major** if any
issue is major, **minor** if any is `Enhancement/minor`, **patch** when every one is `Bug/minor`.
There is no patch/minor/major choice at dispatch any more, and a dispatch refuses - naming every
offending issue - while one carries none of the four, or while nothing is `fixed-in-dev` to release.

An issue whose affected versions are `docs` is exempt on both sides: it changes no Minecraft version,
so nothing a script can call changes, and it rides the release it is in without being labelled and
without deciding its number. A release whose only `fixed-in-dev` issues are docs ones has nothing to
ship and refuses as such.

`scripts/backfill-issue-labels.sh` applies the same decision to the issues that existed before the
type did, from the repository itself: a commit on `development` saying `Fixes #<n>` makes an issue
`fixed-in-dev`, the same commit inside the release tag makes it `resolved`, and an issue with
neither is left alone. It reopens nothing that was closed as not planned.

### Script coverage

`scripts/audit` warns on the pull request when a file under `tests/scripts/` is referenced by
nothing: the file name has to appear somewhere outside the script itself, which covers every real
wiring (a Gradle task, the coordinator, a driver file, another script, a docs page) while still
catching a script that looks like coverage and runs nowhere. One comment, upserted by marker and
deleted when the tree is clean, and the job never fails.

### Ruleset contexts

`Ruleset contexts` (scheduled, and dispatchable) closes the other way a gate goes quiet. It reads
every consumer's rulesets and compares each `required_status_checks[].context` against the check
names that repository's workflows can actually report, following a job's `uses:` into a reusable
workflow so a caller's `<job> / <callee job>` counts as a provider. A matrix name is matched as a
pattern, because the matrix expands it into one check per leg.

It fails on a required context no job reports (naming the ruleset, the context and the workflows it
searched), warns about a ruleset that is `disabled` since that gates nothing, and lists the contexts
that are reported but required nowhere. A literal name is not what GitHub reports: the job's `name:`
is, falling back to its id, which is why the check is about jobs rather than workflows.

Reading another repository's rulesets needs `administration: read` on the app, and its Actions event
policies need `administration: write` - that endpoint has no read-only form - so `rulesets.yml` asks
for write and one token carries both halves. `.github/scripts/rulesets.rb` can also be run against a
checkout and exported lists (`--workflows`, `--rulesets`, `--policies`), which is how the matching
rules are exercised without a ruleset to break.

## Adding a type

1. Add `<product>/types/<type>/<action>/action.yml` (composite; another product type must not be able
   to reach it). A type that is only ever a reusable workflow (`matrix`) ships no action and skips
   steps 2-3.
2. Add `.github/workflows/type-<type>.yml` (`on: workflow_call`).
3. Add one job to `.github/workflows/dispatch.yml` gated on
   `contains(fromJSON(needs.resolve.outputs.types), '<type>')` — `jobs.<id>.uses` cannot be built from
   a matrix, so the type list is enumerated once, there. A type whose workflow triggers itself
   (`release/gh`, `node-suites`, `fork-sync`) needs no dispatch job: it is listed only so that
   `templates.jsonl` can make the file follow it.
4. List it in the relevant `<product>/consumers.jsonl` entries.

## The single tree (`mc-mods-stonecutter/`)

A Stonecutter repository holds every version x loader in one tree: `versions.json` names each node and
the script that builds it, and the nodes are subprojects (`versions/1.19.2-fabric`). Branch lines
still exist - a pull request targets `<mc>/development` - but a line is no longer a *version*: the
same tree sits on every line, and a node is what a test runs against.

That is the whole difference from `mc-mods-version-branches/`, and it is confined to one axis:

| | `mc-mods-version-branches/` | `mc-mods-stonecutter/` |
|---|---|---|
| matrix axis | the line's `loaders` from `.github/metadata.json` | every node in `versions.json` |
| one leg runs | `test<Loader>All` / `test<Loader>Shots` | `test-<node>` / `run-<node>-shots` |
| captures land in | `src/<loader>/mod/run/client/screenshots` | `versions/<node>/run/client/screenshots` |
| baselines | `tests/baselines/<loader>/` | keyed version then loader: `versions/tests/<mc>/baselines/<loader>/`, and `tests/baselines/<loader>/` for the version the root project builds |

A suite's scripts are shared the other way round, and either half can supply one. `tests/scripts/`
holds one version- and loader-agnostic file per suite - the scripts every node runs, with the
version and loader differences handled by the API rather than by a copy of the script - and a
Minecraft version that genuinely has different content to test overrides just that file in
`versions/tests/<mc>/scripts/`. The suite sweep (`node-suites.yml`) probes both trees and a leg
prefers the overlay's copy, so moving a script into the shared tree keeps every node that ran it, and
a version left with only an overlay still gets its own nodes. Nothing in the sweep names a
Minecraft version: the version a repository's root project builds is simply a node whose suite comes
from the shared tree.

A consumer that would rather branch inside one script than split the file has the other route: a
script can ask which game it is running on - `minecheck.minecraftVersion()` - and vary its assertions
in place, with no per-version copy at all.

The `node-matrix` type (`type-node-matrix.yml`) is that axis: it captures each node into
`versions/<node>/run/client/screenshots`, compares against the base branch's baseline tree for that
version and loader, uploads one artifact per node, and the merged `changed-baselines` manifest is
what the mismatch table reads and the chore applies. Everything else - the entry workflow, the slot,
the post-merge chore, the release loop, the issue and rules types - is the version-branches product's
file with this product's paths and tag, except that the tree's three screenshot templates are owned
by `node-screenshots` rather than `screenshots`: the `screenshots` type's dispatched job is a
branch-per-loader capture, and there is nothing for it to capture in a tree, so a tree lists no such
type and nothing dispatches. `node-suites` is the other half: a deliberate sweep across every node,
on a pull request only while it carries the `node-suites` label, because a full tree is a release gate
rather than something each push pays for.

The release follows the same single line: one dispatch releases every node at one version, and the
staged jars are checked against `versions.json` before anything is tagged, so a partial build cannot
be published. `main` only ever receives the release job's promotion PR, and that promotion has to
pass the whole-tree suite before the release job merges it.

Two things keep that from being the only picture. A pull request's matrix runs the nodes of the
Minecraft versions its issue names - the issue form's *Affected Minecraft versions* field, or `all`
for a change that really does touch everything - so a fix to 1.19.2 does not queue the other 36
versions. A change that touches no version at all names `docs` there instead: the matrix then runs no
test leg, and the formatting/plugin job is the whole gate (`skip_versions`, default `docs,metadata`). And a `*/main` promotion runs every node: it has no rules verdict to wait for (the
dispatcher resolves no type for a promotion), so `Merge gate` there is the suite alone, and the
release job waits for that context on the promotion PR before it merges, tags and publishes.

A baseline path is the contract between the four pieces, and it is keyed version then loader -
`versions/tests/1.19.3/baselines/fabric/world-settled.png`, or `tests/baselines/fabric/...` for the
version the root project builds. The manifest carries it, the table groups by it, and the chore
writes it; no workflow derives a baseline root from a loader, because in a tree that would compare
every version against the root project's pictures.

```yaml
- uses: kirjorjos/ci/mc-mods-stonecutter/types/slot/run@mc-mods-stonecutter/v1
```

A repository that moves from version-branches to the single tree changes product, not wiring: its
list entry moves from one folder's `consumers.jsonl` to the other's, and its `types` become
`node-matrix` and `node-suites` in place of `matrix`. No repository is in both lists - the two
layouts cannot share a tree.

## AppImage forks (`appimages/`)

The `appimages/` product, for public forks of an upstream AppImage project that carry custom source
commits. It is not a pull-request check: the workflow runs on a schedule inside the fork.

How the replay works, and why: a custom commit that never moves can only conflict with an upstream
commit that touches it. Upstream's new commits are therefore replayed **on top of** the fork's own
commits (not the fork rebased on upstream). Each replay first cherry-picks the commit, then falls
back to placing its diff positionally (`-U0`), and refuses when the removed lines occur more than
once in the file — the same ladder `git fixlast` uses. Replayed commits keep upstream's author,
committer, dates and message and get new hashes; the custom commit keeps its hash. Branches are
force-pushed with `--force-with-lease`, and a branch that cannot be replayed is left at its last
good tip.

| Piece | What it does |
|---|---|
| `templates/.github/workflows/appimage-fork-sync.yml` | the synced workflow: mirror, merge-up, build, publish, report |
| `types/fork-sync/mirror` | replays upstream onto every mirrored branch, mirrors tags, records state |
| `types/fork-sync/merge-up` | when upstream merges develop into a release branch, merges the fork's develop there too |
| `types/fork-sync/report` | one `upstream-sync` issue per fork, updated per failure and closed on recovery |
| `config/<app>.json` | the per-app settings to copy into the fork as `.github/appimage-fork-sync.json` |

State is `.github/upstream-sync.json` on the fork's default branch: the last upstream commit
consumed per branch, a commit map for release branches (so tags can point at the replayed
equivalent) and the tags already mirrored. It is committed by the job; branches stay clean.

One-time setup for an app:

1. Fork upstream (e.g. `kirjorjos/PrismLauncher`), copy `appimages/config/prismlauncher.json` to
   `.github/appimage-fork-sync.json` on the default branch, commit, and put the custom commits on
   `develop` (and release branches as needed). Enable issues on the fork — a new fork has them off,
   and they are the only channel a failed replay reports through.
2. Add the fork to `appimages/consumers.jsonl` with `"types":["fork-sync"]` only once
   the repository exists — the sync writes to every registered repo, so a registry entry for a fork
   that is not there yet fails the run. The type ships the workflow template; no `type-*.yml` in
   this repository is involved (there is no pull-request check of that name).
3. The first run only mirrors branches and backfills tags and records state; it builds nothing. A
   build is queued when a tag appears whose commit was replayed in that run, and prerelease tags are
   mirrored without a build.
4. Leave the appimage-updater entry pointing at upstream until the fork has published its first
   custom release. The updater reads releases, so switching it earlier means pointing it at a
   repository with none.

A conflict is handed back as an issue in the fork; resolving it locally and pushing is enough, and
the next clean run closes the issue. Builds reuse upstream's own composite actions
(`.github/actions/setup-dependencies`, `.github/actions/package/linux`) at the tagged commit, so the
workflow carries only their paths and the inputs from the config file. The release is published on
purpose — `appimage-updater` ignores drafts.

Limits worth remembering: only Linux is built, so a Windows- or macOS-only break is invisible here;
the workflow assumes the upstream project packages with those composite actions; and a test tag is
never rebuilt, so a custom change ships with the next upstream release.
