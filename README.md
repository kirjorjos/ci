# ci

Shared check types, actions and GitHub housekeeping for my projects, plus the workflow that keeps them in sync.

## Products

| Folder | Serves |
|---|---|
| `mc-mods-stonecutter/` | Minecraft mod repos built as one Stonecutter tree |
| `appimages/` | public forks of an upstream AppImage project carrying custom commits |

A repo opts in via one product's `consumers.json`. Each product is self-contained (templates, types, labels, consumer list, sync script and tests).

## What a consumer gets

Templates, labels and actions. Templates land at the same relative path and are overwritten on every sync, so a consumer's `.github/workflows/` is never hand-edited. Actions are called by reference: `kirjorjos/ci/<product>/types/<type>/<action>@<product>/v<n>`.

## Consumer config

`.github/metadata.json` is the only config shared workflows read: `loaders`, `types`, `build.jdk`, `build.checkTask`, `release`, `setup`. `types` names the check types shared workflows run and sync installs templates for; `loaders` is required by the check workflows.

## Registry

`<product>/consumers.json` is a JSON array of repo names. Each consumer declares its check `types` in its own `.github/metadata.json`; sync reads them from the consumer's default branch. `<product>/templates.jsonl` maps each template to the types that own it. Sync targets every version line.

## Check types

`screenshots`, `lifecycle`, `scripts`, `issues`, `rules`, `matrix`, `node-matrix`, `node-suites`, `node-screenshots`, `release-assets`, `slot`. `matrix` runs inside a run that already holds the version line's test slot.

## Test slot

One expensive run at a time per Minecraft version line, via an orphan `ci-queue/<version>` branch with compare-and-swap pushes. Tiers: post-merge chore/release `-1`, same-repo PRs `0`, forks `1`.

## Issue lifecycle

Labels: `unaddressed` (opened) -> `fixed-in-dev` (merged to development) -> `resolved` (released). Ship size labels: `Enhancement/major`, `Bug/major`, `Enhancement/minor`, `Bug/minor`. Release number derives from open `fixed-in-dev` issues. `docs`-affected issues are exempt.

## Adding a type

Add the action, the `type-<type>.yml` workflow, a dispatch job, and list the type under `types` in each consumer's `.github/metadata.json`.

## Single tree (`mc-mods-stonecutter/`)

Every version x loader is a node in `versions.json`. The matrix runs nodes; baselines keyed by version then loader. `node-suites` sweeps all nodes on demand. One dispatch releases every node at one version.

## AppImage forks (`appimages/`)

Scheduled replay of upstream commits onto a fork: cherry-pick then positional diff (`-U0`). State in `.github/upstream-sync.json`. Conflicts become issues. Linux only.
