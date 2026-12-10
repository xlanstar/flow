# Flow

專為 Apple Silicon 最佳化、以原生效能為核心、具備高度可擴充影像處理管線的 macOS 影片播放器。

它不只是一般播放器，而是結合影片播放引擎、GPU 影像處理框架、AI 影像增強，以及介面與實作分離的模組架構。

## Commands

- `prek`：執行 SwiftFormat、SwiftLint、`scripts/check-settings.sh`、`scripts/check-deps.sh`、`scripts/check-zero-copy.sh`、`scripts/check-sdk-version.sh`、`scripts/check-abi-layout.sh`，以及 `website/prek.toml` 的 oxfmt、oxlint、typecheck、bun test；pre-push 另跑 `scripts/test.sh`
- `scripts/test.sh [<dir>...]`：測試指定 package（預設全部），自動含 `Metrics` trait，並開啟 Metal API 與 shader validation（見 `docs/architecture.md#測試策略`）；各 package 測試超過 `FLOW_TEST_TIMEOUT` 秒（預設 600）即抽樣到 `tmp/test-timeout/`、終止並判失敗；需要 `--filter` 時才直接用 `swift test --package-path <dir>`
- `scripts/generate-project.sh [--lsp]`：產生 Flow.xcodeproj；修改 `project.yml` 或增刪 `Apps/FlowMac` 檔案後必跑。`--lsp` 另產生 `buildServer.json` 供 sourcekit-lsp 使用。修改 FlowMac 後以 `xcodebuild -scheme FlowMac -skipPackagePluginValidation build` 驗證
- `scripts/generate-brand.py [--png DIR]`：由幾何重新產生 `brand/`、`Apps/FlowMac/AppIcon.icon` 與網站的 favicon、og.png；品牌素材只改腳本，見 `docs/brand.md`
- `swift run -c release --package-path Benchmarks FormatMatrix [--filter REGEX] [--frame N]`：各編碼、像素格式、色彩空間經 player 畫出同一幀，與參考比較並合成 `tmp/format-matrix/sheet.png`；需 Homebrew ffmpeg，見 `docs/architecture.md#測試策略`
- `swift run -c release --package-path Benchmarks ShaderBench [--filter REGEX] [--out DIR] [--reference DIR]`：display pass 與 `FlowEffects` 節點每幀的 GPU 時間與輸出偏移；`Benchmarks/ShaderBench/ab.py BASE NEW` 交替比較兩個 build，見 `docs/benchmark.md#shader`
- `scripts/build.sh`：建置 Flow.xcarchive、Flow.app、flow-module（ad hoc）
- `scripts/install.sh`：建置並以發行版的 Cask 經 local tap `local/flow` 安裝到本機，免等發行
- `scripts/sign.sh [--no-notarize]`：簽章並打包 DMG 與 flow-module 的 zip
- `scripts/release.sh <major|minor|patch>`：更新版本與 `CHANGELOG.md` 並打 tag；推送 tag 後由 CI 建置並發 GitHub Release。分支規則見 `.agents/skills/release/`
- `bun --cwd website run dev|build|preview|test|e2e`：官網；建置會檢查 `docs/` 連結、Sidebar 與 `Benchmarks/History/`，修改 `docs/` 後必跑 `build` 與 `test`；`test` 另檢查 `roadmap/` 的連結與程式碼註解引用的 `docs/` 錨點，修改 `roadmap/` 後必跑；`e2e` 對建置產物跑 Playwright 冒煙測試

### Benchmark

設計與 gate 見 `docs/benchmark.md`；執行前提、exit status 與環境變數見 `scripts/bench.sh --help`。以下指令在 repo 根目錄執行；filter 是須完整符合 benchmark 名稱的 regex，名稱以 `list` 查。

```sh
scripts/bench.sh                   # size + micro；修改熱路徑、FlowGraph、Core 或依賴後必跑
scripts/bench.sh size              # binary size；只對 baseline gate
scripts/bench.sh micro [filter]    # micro benchmark，對照 Thresholds/ 與 baseline
scripts/bench.sh playback [filter] # 播放情境，對照 Thresholds/ 與 baseline
scripts/bench.sh launch [filter]   # 螢幕上啟動 Flow.app 到首幀（cold 需 sudo、warm）；只比 Thresholds/
scripts/bench.sh compete [filter]  # Flow.app 對 IINA、mpv、VLC、QuickTime Player；只報告
scripts/bench.sh compare [target]  # 上次 size、micro 或 playback 對 History/ 最新紀錄的 Markdown diff，不重跑；供 PR
scripts/bench.sh list [target]     # filter 可比對的 benchmark 名稱
scripts/bench.sh baseline          # 在 gate 機器記錄本機 baseline 並追加到 History/，History/ 獨立 commit
```

## Principles

- **介面與實作分離**：核心只定義介面，並掌管邏輯、生命週期與控制平面；解碼、渲染、輸出等具體實作一律為可替換模組。
- **Zero-copy 優先**：解碼輸出到顯示全程停留在 IOSurface／`CVPixelBuffer`／`MTLTexture`，不在 CPU 端搬運像素。
- **一切皆節點**：影像處理以 Frame Graph／Display Graph 表達，核心只定義節點與 runtime 介面，Metal、VapourSynth 等 runtime 由模組實作。
- **一切皆指令／屬性**：UI、快捷鍵、App Intents、模組全部透過統一的 Command／Property 系統操作播放器（借鏡 mpv）。
- **可量測**：每個階段都有 signpost 與即時統計，任何效能決策要有數據支撐。

## Architecture

- `Packages/Core/Sources/Contract`：契約（`FlowMedia`、`FlowDiagnostics`、`FlowPlayerAPI`、`FlowSettingsAPI`、`FlowModuleAPI`）
- `Packages/Core/Sources/Kernel`：Kernel（`FlowEngine`、`FlowGraph`、`FlowController`、`FlowSettings`、`FlowComponents`、`FlowModuleHost`）
- `Packages/Core/Sources/Development`：開發用（`FlowSampling`、`FlowTestSupport`），App 不連結
- `Modules/*`：擴充點的具體實作
- `Packages/Composition`：唯一組裝模組之處
- `Packages/UI`、`Packages/MCP`、`Apps/FlowMac`：前端與 App，只經 `PlayerAPI` 操作播放器
- `Packages/CLI`：命令列工具 `flow`，只用 Foundation，經 `flow://open` 與 Unix socket 交給 App

## Conventions

- 任務符合任一 Skill 的 description 時，修改前先讀完該 `SKILL.md`，不可以 `docs/` 代替；Skill 與本文件衝突時以 Skill 為主
- 修改熱路徑（Demuxer、VideoDecoder、AudioOutput、Presenter、SPSC ring、FFmpeg／dav1d／libass 橋接）前必讀 `docs/architecture/engine.md#執行緒分級`、`docs/architecture/engine.md#spsc-ring-buffer`、`docs/architecture/engine.md#zero-copy` 與 `docs/architecture/packages.md#c-函式庫`
- 修改跨 package 前先讀 `docs/architecture/packages.md#邊界規則`；目錄、分層與依賴方向見 `docs/architecture/packages.md`，資料流見 `docs/architecture.md#系統總覽`。
- 使用者可見的變更在同一個 commit 記到 `CHANGELOG.md` 的 `[Unreleased]`；區段只能用 `Added`、`Fixed`、`Improvement`，不得新增其他區段
- 文件跟註解必須簡短
- `docs/` 只寫已實作的使用說明、指引與設計，不寫「目前」「待實作」等標記；未實作的內容放 `roadmap/`，章節標題與 `docs/` 對應文件一致（`roadmap/architecture.md` 以 H2 對應 `docs/architecture.md` 與 `docs/architecture/*.md`）。`roadmap/` 可連到 `docs/`，`docs/` 不可連到 `roadmap/`
- 功能完成時，在同一個 commit 把對應段落從 `roadmap/` 搬到 `docs/` 並改寫成現況
- `docs/requirements.md` 的需求若 `roadmap/` 尚無規劃與設計，行尾標「— 待規劃」（`docs/` 不寫狀態標記的唯一例外）；新增需求時一併判斷，在 `roadmap/` 補上設計的同一個 commit 移除標記
- 支援格式只寫在 `docs/codecs.md`，其他文件以連結引用、不重複列舉；變更 `scripts/build-ffmpeg.sh` 啟用的元件、解碼器的 `support`，或引用 `docs/codecs.md` 的程式碼時，在同一個 commit 更新它
- 程式碼註解引用文件時寫「路徑 + 錨點」（如 `docs/architecture/engine.md#解碼策略`；引用整份文件時省略錨點），只引用 `docs/`
- `docs/` 檔名用 kebab-case（如 `getting-started.md`），即網站 slug
- 用詞須一致：同一概念只用一種寫法，不混用近義詞或全半形符號
- 使用者設定（設定視窗與 `settings.json` 改的值）一律稱 Settings／設定；Configuration 只用於程式內的建構參數（如 `EngineConfiguration`）；「配置」專指記憶體配置；不用「設置」「偏好設定」。型別不直接命名為 `Settings`（與 SwiftUI 的 `Settings` scene 撞名）
- 實作註解只寫 Why；公開 API 以簡短 `///` 說明用法
- 僅以 GitHub Release 與 Homebrew Cask 發行，不上架 Mac App Store；不需為 App Sandbox 或 App Store 審查做設計取捨
- 新增第三方依賴前確認授權，並更新 `THIRD_PARTY_NOTICES.md`
- SwiftLint／SwiftFormat 抑制只用 `disable:next`／`disable:this` 指定規則，並以 `-` 附理由；新增 opt-in rule 一次一條

## Documentations

- `docs/getting-started.md`: 快速上手
- `docs/installation.md`: 安裝與從原始碼建置
- `docs/codecs.md`: 支援格式（檔案格式、影像與音訊編碼）
- `docs/settings.md`: 設定、保存位置與播放屬性
- `docs/cli.md`: 命令列工具 `flow` 與 `flow://open` 連結
- `docs/properties.md`: Property 的設計規則、清單與行為
- `docs/requirements.md`: 需求清單
- `docs/architecture.md`: 架構總覽：原則、技術選型、系統總覽、可觀測性、ADR、風險
- `docs/architecture/packages.md`: 套件劃分、分層、邊界規則與 C 函式庫橋接
- `docs/architecture/engine.md`: 播放引擎：執行緒與熱路徑分級、SPSC ring、核心協定、zero-copy、時鐘與 Seek
- `docs/architecture/rendering.md`: Display Graph 與渲染實作
- `docs/architecture/modules.md`: 模組模型與 Module API
- `docs/architecture/player-api.md`: Command／Property 系統與平台整合
- `docs/architecture/audio.md`: 音訊輸出
- `docs/architecture/subtitles.md`: 字幕
- `docs/benchmark.md`: Benchmark 設計與 gate
- `docs/compete.md`: 與 IINA、mpv、VLC、QuickTime Player 的比較結果（`compete --record` 產生）
- `docs/brand.md`: 品牌圖形、配色與 App 圖示
- `docs/mcp.md`: MCP server 使用說明
- `docs/module-sdk.md`: 模組開發：`flow-module`、`FlowModuleSDK`、`.flowmodule` 與版本
- `website/DESIGN.md`: 官網設計與規格
- `roadmap/architecture.md`: 未實作的架構設計與待決策
- `roadmap/benchmark.md`: 未實作的 Benchmark 設計
- `roadmap/implementation-plan.md`: 實作計畫、已知問題與下一步
- `LICENSE`: Apache-2.0
- `THIRD_PARTY_NOTICES.md`: 第三方授權與 LGPL 履行
