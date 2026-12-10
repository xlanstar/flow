# 簽章與本機建置

## 1. 簽章

| 建置 | 簽章 | Hardened Runtime | Gatekeeper |
| --- | --- | --- | --- |
| 本機 | ad hoc（`CODE_SIGN_IDENTITY: "-"`） | 關閉：archive 不含 `get-task-allow`，開啟時 Instruments 無法 attach | 需在「隱私權與安全性」手動允許 |
| 發行 | Developer ID + notarization | 開啟：由 `scripts/sign.sh` 重新簽章時啟用 | 直接通過 |

- Entitlements 只有 `com.apple.security.cs.disable-library-validation`（`Apps/FlowMac/FlowMac.entitlements`，`project.yml` 的 `CODE_SIGN_ENTITLEMENTS`）：在行程內載入使用者以 Homebrew 安裝、非 Flow 簽章的 dylib（`docs/architecture/modules.md#模組模型`）。ad hoc 建置即帶入，`scripts/sign.sh` 以 `--preserve-metadata=entitlements` 保留，並與該檔比對，不同即失敗。不加 `allow-jit`。
- Bundle ID：`dev.lanstar.flow`。
- `scripts/build.sh` 只建置，產出 ad hoc 簽章的 app，可直接以 Instruments 剖析。`scripts/sign.sh` 由內而外以 Developer ID 重新簽章該 app 的複本，不經 Xcode export，因此 Xcode 不需 Team 設定。
- `flow-module` 與 `flow-module-conformance`：`scripts/build.sh` 以 SwiftPM 建置（arm64、Release），`scripts/sign.sh` 以 Developer ID 與 Hardened Runtime 簽章（identifier `dev.lanstar.flow-module`，無 entitlements；`dev.lanstar.flow-module-conformance`，同 Flow.app 載入 ad hoc 簽章的模組，以 `packaging/flow-module-conformance.entitlements` 關閉 library validation）並一起打包為 `flow-module-<version>.zip`。zip 與單一執行檔無法 staple，notarization 的 ticket 由 Gatekeeper 線上查詢。

## 2. 本機建置

CI 失敗時可在本機重現：

```sh
scripts/build-ffmpeg.sh
scripts/build-libass.sh
scripts/build-dav1d.sh
scripts/build-glslang.sh
scripts/build.sh                  # 重新產生專案並建置 Flow.xcarchive、Flow.app、flow-module、flow-module-conformance（ad hoc）
scripts/sign.sh                   # 簽章並打包 DMG 與 zip；--no-notarize 不做 notarization
```

產物在 `build/release/`：`Flow.xcarchive`（含 dSYM）、`Flow.app`、`flow-module`、`flow-module-conformance`（ad hoc）、`signed/Flow.app`、`signed/tools/`（兩者，Developer ID）、`Flow-<version>.dmg`、`flow-module-<version>.zip`。Team ID 預設取鑰匙圈中唯一的 Developer ID Application 憑證，notarytool profile 預設為 `notary`；可用 `TEAM_ID`、`NOTARY_PROFILE` 覆寫。

App 內含：

- `Contents/Frameworks/`：FFmpeg、FriBidi 動態 framework（LGPL）
- `Contents/Helpers/flow`：命令列工具（`docs/cli.md`），`scripts/sign.sh` 與 framework 一起以 Hardened Runtime 簽章
- `Contents/Resources/Licenses/`：`LICENSE`、`NOTICE`、`THIRD_PARTY_NOTICES.md`、`Vendor/Licenses/` 的各函式庫；`scripts/build.sh` 以 `scripts/check-licenses.sh` 比對來源，缺檔或內容不同即失敗。`Vendor/Licenses/` 新增函式庫時須在 `project.yml` 加對應的 folder reference
