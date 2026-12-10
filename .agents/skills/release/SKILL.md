---
name: release
description: Flow's release policy and workflow, covering SemVer, main and release/X.Y branches, backports, CHANGELOG.md, scripts/release.sh, the release CI, Developer ID signing and notarization, the Homebrew Cask and the flow-module formula, the module SDK mirror, the Rust SDK's crates.io publishing, and the website deploy. Use when cutting a major, minor, or patch release, backporting a fix, editing release scripts, packaging/homebrew/, .github/workflows/release.yml, module-sdk.yml, rust-sdk.yml or website.yml, or debugging a failed release build.
---

# Release

需求見 `docs/requirements.md` PLAT-05；決策見 `docs/architecture.md#架構決策` ADR 14；授權履行見 `THIRD_PARTY_NOTICES.md`。

- GitHub Release 附 `Flow-<version>.dmg` 與模組作者的工具 `flow-module-<version>.zip`（同版本）；Homebrew Cask `flow` 與 formula `flow-module` 在 [`xlanstar/homebrew-tap`](https://github.com/xlanstar/homebrew-tap)（`brew install --cask xlanstar/tap/flow`、`brew install xlanstar/tap/flow-module`）。不上架 Mac App Store、不啟用 App Sandbox。
- 模組 SDK（`Packages/ModuleSDK`）不隨 Flow 發行：`main` 上變更時由 CI 同步到 [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk)，以 `VERSION` 打 tag（[`references/ci.md`](references/ci.md) §4）。Rust SDK（`SDK/rust`）亦然：`main` 上變更時由 CI 以 `SDK/rust/VERSION` 發布到 crates.io（§5）。
- 本機只打版本 tag；建置、簽章、notarization、上傳與網站部署由 CI 執行。

參考文件：

- [`references/ci.md`](references/ci.md)：CI 流程、secrets、Homebrew Cask 與 formula、模組 SDK 同步、網站部署
- [`references/signing.md`](references/signing.md)：簽章、本機建置與產物

## 1. 版本

SemVer `MAJOR.MINOR.PATCH`，tag 為 `v<version>`：

- **major**：不相容變更，如移除功能、設定或資料無法沿用、提高最低系統版本
- **minor**：新功能；1.0 前可含不相容變更
- **patch**：只含修正，不加功能

分支：

- **`main`**：開發；發 major、minor
- **`release/X.Y`**：維護 X.Y 系列；發 patch。首次需要 patch 時才從 `vX.Y.0` 建立

- 版本號只存在 `project.yml` 的 `MARKETING_VERSION`，代表此分支最近一次發行的版本，只由 `scripts/release.sh` 修改。
- `CFBundleVersion` 等於版本號，build 號依 SemVer 排序，backport 的 `1.2.1` 小於 `1.3.0`。
- Patch 不從 `main` 發，因為 `main` 可能含未發行的功能。最新系列的修正也走 `release/X.Y`。
- 修正先合進 `main`，再以 `cherry-pick -x` 帶到各 `release/X.Y`。`main` 已無對應程式碼時，才直接 commit 到 release 分支。

## 2. 發行

```sh
# major／minor
git switch main
scripts/release.sh minor          # 或 major；無參數時印出目前版本
git push origin main v<version>

# patch（含 backport 到舊系列）
git switch release/1.2 2>/dev/null || git switch -c release/1.2 v1.2.0
git cherry-pick -x <commit>...
scripts/release.sh patch
git push origin release/1.2 v<version>
```

Major、minor 執行 `scripts/release.sh` 前，先在 gate 機器跑 `scripts/bench.sh compete --record`，把 `Benchmarks/History/Compete/` 與 `docs/compete.md` 獨立 commit（`docs/benchmark.md#競品比較`）。

每次發行前在 gate 機器以 `scripts/bench.sh baseline` 記錄此版，`History/` 獨立 commit，使每個 tag 上最新的 `History/` 紀錄即該版。再 review `totalBytes` 與前一版的差異（`docs/benchmark.md#抽象化稅`）；`git log` 須只列出 `History/` 與 release 的 commit，否則前一版的紀錄較舊，差異含更早的變更：

```sh
git show v<前一版>:Benchmarks/History/m4-max.jsonl | jq -sc 'max_by(.date)' > tmp/previous-release.json
git log --oneline "$(jq -r .commit tmp/previous-release.json)..v<前一版>"
scripts/bench.sh size
scripts/bench.sh compare --against tmp/previous-release.json size
```

`scripts/release.sh` 檢查分支與工作區、修改 `MARKETING_VERSION`、更新 `CHANGELOG.md`、commit `chore(release): v<version>`、建立 tag；不會 push。Push 前先向使用者確認。

## 3. CHANGELOG

- 使用者可見的變更與程式碼在同一個 commit 記到 `CHANGELOG.md` 的 `## [Unreleased]`，放在對應的 `###` 段落。
- `scripts/release.sh` 把條目搬到 `## [<version>] - <date>` 並省略空段落；`[Unreleased]` 保留空的 `###` 標題。沒有條目時拒絕發行。
- 該版本段落即 GitHub Release 的內容。
- Backport 時條目隨 cherry-pick 帶到 release 分支的 `[Unreleased]`；衝突時保留條目。`main` 不含舊系列的 patch 段落，該修正列在 `main` 的下一版。
