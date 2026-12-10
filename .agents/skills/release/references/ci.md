# CI 與 Homebrew

## 1. CI

推送 `v<version>` tag 觸發 `.github/workflows/release.yml`（runner `xcode-27`）：

1. 確認 tag 與 `MARKETING_VERSION` 一致，並從 `CHANGELOG.md` 取出 `[<version>]` 段落；任一不符則中止
2. 建置 FFmpeg、libass、dav1d、glslang 與 SPIRV-Cross（以 `scripts/build-ffmpeg.sh`、`scripts/build-libass.sh`、`scripts/build-dav1d.sh`、`scripts/build-glslang.sh` 與共用的 `scripts/lib/vendor.sh` 的雜湊快取；libass、dav1d 需要 meson、ninja，glslang 需要 cmake、ninja）
3. 匯入簽章憑證與 notarytool 憑證到暫時鑰匙圈
4. `scripts/generate-project.sh`、`scripts/build.sh`、`scripts/sign.sh`：Flow.app、`flow-module` 與 `flow-module-conformance`
5. 建立 GitHub Release：DMG、`flow-module-<version>.zip`，以及 FFmpeg、FriBidi（LGPL）的原始碼 tarball 與 `BUILD_CONFIG.txt`。只有最高版本標為 Latest，backport 不會蓋過最新版
6. 最高版本才更新 tap（§3）；獨立的 `tap` job，失敗時可單獨重跑
7. 最高版本才部署網站：`website` job 以 tag 呼叫 `.github/workflows/website.yml`；backport 不會以舊版文件覆蓋網站

`check.yml` 在 PR 與推送到 `main` 時跑 prek、`scripts/test.sh`，`website` job 建置後跑 `bun test` 與 Playwright 冒煙測試。PR 的網站預覽：`website-preview.yml` 對同 repo 的 PR 上傳未部署的 Worker 版本，網址 `pr-<number>-…workers.dev` 寫在 job summary，用同一組 Cloudflare secrets。

手動部署網站：Actions › Website › Run workflow，「Use workflow from」選 branch 或 tag。從 `main` 部署會一併發布尚未發行的文件與 `Benchmarks/History/`；版本為 `0.0.0` 時下載按鈕停用。

CI 失敗時的本機重現見 [`signing.md`](signing.md) §2。

## 2. Secrets

| Secret | 內容 |
| --- | --- |
| `DEVELOPER_ID_P12` | Developer ID Application 憑證與私鑰的 `.p12`，base64 編碼 |
| `DEVELOPER_ID_P12_PASSWORD` | `.p12` 密碼 |
| `NOTARY_KEY` | App Store Connect API key（`.p8`）內容 |
| `NOTARY_KEY_ID` | API key ID |
| `NOTARY_ISSUER_ID` | Issuer ID |
| `TAP_DEPLOY_KEY` | `xlanstar/homebrew-tap` 可寫入的 deploy key 私鑰 |
| `MODULE_SDK_DEPLOY_KEY` | `xlanstar/flow-module-sdk` 可寫入的 deploy key 私鑰（§4） |
| `CARGO_REGISTRY_TOKEN` | crates.io 的 API token，scope `publish-update`，限 `flow-module-sdk`、`flow-module-sdk-sys`（§5） |
| `CLOUDFLARE_API_TOKEN` | 權限 Workers Scripts:Edit、Zone:Workers Routes:Edit（`lanstar.dev`） |
| `CLOUDFLARE_ACCOUNT_ID` | Worker 與 `lanstar.dev` 所在的 Cloudflare 帳號 |

```sh
# 鑰匙圈存取 › 我的憑證 › 匯出 Developer ID Application 為 .p12
base64 -i DeveloperID.p12 | gh secret set DEVELOPER_ID_P12
gh secret set DEVELOPER_ID_P12_PASSWORD
# App Store Connect › 使用者與存取權限 › 整合 › 團隊密鑰，角色 Developer
gh secret set NOTARY_KEY <AuthKey_<id>.p8
gh secret set NOTARY_KEY_ID --body <id>
gh secret set NOTARY_ISSUER_ID --body <issuer>
# 只能寫入單一 repo、不會過期；私鑰設為 secret 後即刪除
for pair in homebrew-tap:TAP_DEPLOY_KEY flow-module-sdk:MODULE_SDK_DEPLOY_KEY; do
  ssh-keygen -q -t ed25519 -N '' -C xlanstar/flow -f key
  gh repo deploy-key add key.pub -R "xlanstar/${pair%%:*}" --allow-write --title xlanstar/flow
  gh secret set "${pair#*:}" <key
  rm key key.pub
done
# crates.io › Account Settings › API Tokens；首次發布前 crate 尚不存在，先以 publish-new 建立，發布後改為只限兩個 crate 的 publish-update
gh secret set CARGO_REGISTRY_TOKEN
# Cloudflare › My Profile › API Tokens
gh secret set CLOUDFLARE_API_TOKEN
gh secret set CLOUDFLARE_ACCOUNT_ID --body <account-id>
```

## 3. Homebrew

- 範本為 `packaging/homebrew/flow.rb`（Cask）與 `packaging/homebrew/flow-module.rb`（formula），`@VERSION@`、`@SHA256@` 由 CI 代入後寫到 tap 的 `Casks/flow.rb` 與 `Formula/flow-module.rb`，同一個 commit `flow <version>`。只改範本，不直接改 tap。
- `scripts/install.sh` 以同一 Cask 範本經 local tap `local/flow` 安裝本機建置，可在發行前驗證範本。
- SHA-256 取自已發布的 DMG 與 zip，即使用者下載的檔案；寫入前以 `brew style` 檢查。
- Formula 安裝 zip 中預先建置、已 notarize 的 `flow-module` 與 `flow-module-conformance`，不從原始碼建置。
- 只有最新系列更新；backport 會讓 Cask 與 formula 降版，因此不更新。
- Token `flow` 與 homebrew/core 的 formula 同名：`brew` 指令須加 `--cask`，`brew install flow` 會裝到該 formula。命令列工具 `flow` 以 `binary` 連結到 `PATH`，與該 formula 的指令同名，兩者不能同時連結。

## 4. 模組 SDK

`.github/workflows/module-sdk.yml` 在 `main` 的 `Packages/ModuleSDK` 變更時（或手動 Run workflow）同步 SDK，與 Flow 的發行無關：

1. `git subtree split --prefix=Packages/ModuleSDK`；同一歷史產生同樣的 commit，推到 [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) 的 `main` 皆為 fast-forward
2. `Packages/ModuleSDK/VERSION` 在該 repo 尚無 tag 時，在 split 的 commit 打該 tag（不加 `v`，如 `0.1.0`）；已有 tag 時不移動，只在 job 留 notice。要發布 SDK 的變更須更新 `VERSION`（`docs/architecture/modules.md#sdk`）

- 該 repo 為唯讀鏡像，不收 PR、不直接 push；變更一律改 `Packages/ModuleSDK`。鏡像出現其他 commit 時 push 會失敗，須先還原該 repo 的 `main`。
- 首次同步前建立空的公開 repo `xlanstar/flow-module-sdk`（不含 README，以免 push 失敗），並設定 `MODULE_SDK_DEPLOY_KEY`（§2）。
- 首次發行 Flow 前，以 Actions › Module SDK › Run workflow 手動同步一次：發行的 `flow-module init` 依賴該 repo 的 `VERSION` tag，tag 不存在時 `flow-module build` 失敗。

## 5. Rust SDK

`.github/workflows/rust-sdk.yml` 在 `main` 的 `SDK/rust` 變更時（或手動 Run workflow）發布 crate，與 Flow 的發行無關：

1. 依序處理 `flow-module-sdk-sys`、`flow-module-sdk`：crates.io 尚無 `SDK/rust/VERSION` 該版本者以 `cargo publish --locked` 發布，已有者只在 job 留 notice。要發布變更須更新 `VERSION`；`SDK/rust/Cargo.toml` 的版本與 crate 間的依賴須相同（`scripts/check-sdk-version.sh`）
2. 未設定 `CARGO_REGISTRY_TOKEN`（§2）時略過並留 warning

- crates.io 的版本發布後不能修改或刪除（只能 yank），發布前以 `cargo publish --workspace --dry-run`（`check.yml` 的 Rust job）確認。
- 部分發布後失敗（如 `flow-module-sdk-sys` 已發布、`flow-module-sdk` 失敗）時，修正後重跑 workflow 即接續。
- 首次發行 Flow 前發布一次：發行的 `flow-module init --lang rust` 依賴 crates.io 上的該版本，不存在時 `flow-module build` 失敗。
