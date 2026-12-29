# Contributing

## Branches

This repository is a single Stonecutter tree, so there is no longer one branch per Minecraft
version. `development` holds the tree (`versions.json` lists every version-loader node), and a
release is a `v<version>` tag on that branch. Your release version lives in `gradle.properties`
under `{reponame}.version`, where `{reponame}` is the lowercased repository name (for example
`globalcontrols.version` for `kirjorjos/GlobalControls`). That is separate from `minecheck_version`,
which pins the Minecheck Gradle plugin/tool. Every jar in a release comes from that one commit.

Do your work on `development-issue-<n>`, where `<n>` is the issue the branch addresses. If one
branch closes several issues, include all their numbers separated by `+`:
`development-issue-42+57`. The branch name is checked: the rules check closes a pull request into
`development` whose source branch does not name an issue. The matrix runs the union of every named
issue's **Affected Minecraft versions** (deduplicated), and the merge records `Fixed in` on each of
them.

The old `<version>/development` and `<version>/main` lines belong to 3.x, when each branch shipped
one Minecraft version. They are frozen now; fixes go to `development` and reach every node.

## Issues

The **Affected Minecraft versions** field on the issue form is validated against the versions that
have a `development` branch. An issue naming a version that does not exist is closed automatically;
open a new one with a supported version instead of editing the old one back. `all` is accepted and
means every version the tree has a node for: the issue gets labelled with all of them, and its pull
request runs the whole matrix.

## Pull requests

- Reference the issue with `Addresses #<n>`. Use `Closes`/`Fixes` only when merging should close
  it; releases close issues, so a stray closing keyword in a commit subject closes too early.
- Say which checks you ran. If you could not run a check, report that as a limitation instead of
  leaving it out.
- Keep unrelated formatting out of the diff; it should read as one idea.

## Commits

- Write the subject in the imperative, as one sentence, with no trailing period.
- The body explains why, not what.

## Screenshots and baselines

A pixel change is a deliberate change. The pull request receives a comment naming every capture
that moved, and the regenerated baselines arrive in the post-merge chore commit. Do not hand-edit
`tests/baselines/` in a feature branch.

A node declares its screenshots by vendoring `screenshots-client.lua`; it does not declare a
baseline tree. A loader with no baseline yet still runs the suite: with nothing committed, every
capture is reported as an addition, and the post-merge chore writes the whole set. That write is
the loader's first baseline commit.
