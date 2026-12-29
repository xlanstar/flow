---
name: release
description: Flow's release policy and workflow, covering SemVer, main and release/X.Y branches, backports, CHANGELOG.md, scripts/release.sh, the release CI, Developer ID signing and notarization, the Homebrew Cask and the flow-module formula, the module SDK mirror, the Rust SDK's crates.io publishing, and the website deploy. Use when cutting a major, minor, or patch release, backporting a fix, editing release scripts, packaging/homebrew/, .github/workflows/release.yml, module-sdk.yml, rust-sdk.yml or website.yml, or debugging a failed release build.
---

# Release

Requirement: PLAT-05 in `docs/requirements.md`. Decision: ADR 14 in `docs/architecture.md#decisions`. License obligations: `THIRD_PARTY_NOTICES.md`.

- A GitHub Release carries `Flow-<version>.dmg` and the module authors' tools `flow-module-<version>.zip`, both with the same version. The Homebrew Cask `flow` and the formula `flow-module` are in [`xlanstar/homebrew-tap`](https://github.com/xlanstar/homebrew-tap) (`brew install --cask xlanstar/tap/flow`, `brew install xlanstar/tap/flow-module`). No Mac App Store, no App Sandbox.
- The module SDKs are released apart from Flow, by CI, when they change on `main`:
  - Swift (`Packages/ModuleSDK`): mirrored to [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) and tagged with its `VERSION` ([`references/ci.md`](references/ci.md) §4)
  - Rust (`SDK/rust`): published to crates.io at `SDK/rust/VERSION` (§5)
- Locally you only create the version tag. CI builds, signs, notarizes, uploads, and deploys the website.

References:

- [`references/ci.md`](references/ci.md): CI steps, secrets, Homebrew Cask and formula, module SDKs, website deploy
- [`references/signing.md`](references/signing.md): signing, local build, and its output

## 1. Versions

SemVer `MAJOR.MINOR.PATCH`, tagged `v<version>`:

- **major**: incompatible changes, such as a removed feature, settings or data that no longer carry over, or a higher minimum macOS
- **minor**: new features; before 1.0 it may include incompatible changes
- **patch**: fixes only, no features

Branches:

- **`main`**: development; major and minor releases
- **`release/X.Y`**: maintains X.Y; patch releases. Create it from `vX.Y.0` when the first patch is needed

Rules:

- The version is only in `MARKETING_VERSION` in `project.yml`: the last release on that branch. Only `scripts/release.sh` changes it.
- `CFBundleVersion` equals the version, so builds sort by SemVer: a backported `1.2.1` stays below `1.3.0`.
- Never cut a patch from `main`, which may hold unreleased features. Fixes to the latest series also go through `release/X.Y`.
- Merge a fix to `main` first, then `cherry-pick -x` it to each `release/X.Y`. Commit directly to a release branch only when `main` no longer has the code.

## 2. Release

Before every release, on the gate machine:

1. Major and minor only: run `scripts/bench.sh compete --record`, and commit `Benchmarks/History/Compete/` and `docs/compete.md` on their own (`docs/benchmark.md#comparison-with-other-players`).
2. Record this version with `scripts/bench.sh baseline` and commit `History/` on its own, so the latest `History/` record at each tag is that version.
3. Review how `totalBytes` changed since the previous version (`docs/benchmark.md#abstraction-tax`). `git log` must list only `History/` and release commits; otherwise the previous record is older than its tag and the difference includes earlier changes:

```sh
git show v<previous>:Benchmarks/History/m4-max.jsonl | jq -sc 'max_by(.date)' > tmp/previous-release.json
git log --oneline "$(jq -r .commit tmp/previous-release.json)..v<previous>"
scripts/bench.sh size
scripts/bench.sh compare --against tmp/previous-release.json size
```

Then cut the release:

```sh
# major or minor
git switch main
scripts/release.sh minor          # or major; without an argument it prints the current version
git push origin main v<version>

# patch, including backports to an older series
git switch release/1.2 2>/dev/null || git switch -c release/1.2 v1.2.0
git cherry-pick -x <commit>...
scripts/release.sh patch
git push origin release/1.2 v<version>
```

`scripts/release.sh` checks the branch and that the working tree is clean, sets `MARKETING_VERSION`, updates `CHANGELOG.md`, commits `chore(release): v<version>`, and creates the annotated tag. It does not push. Ask the user before pushing: the tag starts the release.

## 3. CHANGELOG

- Changelog entries are written in English.
- Record a user-visible change in the same commit as the code, under `## [Unreleased]` in `CHANGELOG.md`, in the matching section: `### Added`, `### Improvement`, or `### Fixed`.
- `scripts/release.sh` moves the entries to `## [<version>] - <date>`, leaves out empty sections, and keeps the empty `###` headings under `[Unreleased]`. It refuses to release without entries.
- `scripts/release.sh` and `release.yml` parse these headings, so keep their exact form. The version's section becomes the text of the GitHub Release.
- In a backport, the entry comes with the cherry-pick into `[Unreleased]` of the release branch; keep it when resolving conflicts. `main` has no sections for patches of older series: the fix is listed in `main`'s next version.
