# 套件劃分

> Swift Packages 的目錄、命名、分層、契約劃分、依賴方向、邊界規則與 C 函式庫橋接。總覽見 [`architecture.md`](../architecture.md)。

## 目錄

```
Flow/
├── Apps/FlowMac/                # App target
├── Benchmarks/                  # package-benchmark（docs/benchmark.md）
├── Packages/
│   ├── Core/                    # 播放器核心，不含實作；target 位於 Sources/<層>/<target>/，測試位於 Tests/<層>/
│   │   ├── Contract/            # 契約，見「契約劃分」
│   │   │   ├── FlowMedia/
│   │   │   ├── FlowDiagnostics/
│   │   │   ├── FlowPlayerAPI/
│   │   │   ├── FlowSettingsAPI/
│   │   │   └── FlowModuleAPI/
│   │   ├── Kernel/
│   │   │   ├── FlowComponents/  # ComponentStore、ComponentRegistrar：依擁有者記錄、排序與撤銷元件
│   │   │   ├── FlowGraph/       # Display Graph 編譯、pass 切分、成本估算；Frame Graph 的分段（FramePlan）與時間驗證
│   │   │   ├── FlowController/  # PlayerController（PlayerAPI、PlayerBackend、SettingsSink 實作）、PropertyStore、VocabularyRegistrar、內建 Property 目錄、按鍵綁定
│   │   │   ├── FlowSettings/    # settings.json 與 input.conf 的讀寫與監看（SettingsFile、JSONC）
│   │   │   ├── FlowEngine/      # PlayerSession、執行緒、佇列、時鐘與 A/V 同步、Seek、元件選擇與 fallback
│   │   │   └── FlowModuleHost/  # 模組啟用／停用
│   │   └── Development/         # Core 自身的測試也用，故留在 Core
│   │       ├── FlowSampling/    # 行程／執行緒／記憶體取樣器
│   │       └── FlowTestSupport/ # mock 模組、RecordingComponentRegistrar、fixture、MemorySource
│   ├── CLI/                     # 命令列工具 flow（FlowCLITool）與它和 App 共用的 FlowCLI：flow://open 連結、Command socket
│   ├── Composition/             # FlowComposition：唯一組裝 Modules/* 之處；App 與 Benchmarks 共用
│   ├── IntegrationTests/        # 真實模組 + mock 或 offscreen 輸出的端到端播放測試
│   ├── Library/                 # FlowLibrary：播放紀錄與單檔覆寫（SwiftData）
│   ├── MCP/                     # FlowMCP：MCP server（Streamable HTTP，僅 loopback）
│   ├── ModuleSDK/               # FlowModuleABI：外部模組的 C ABI（flow_module.h 的副本）；FlowModuleSDK、FlowModuleSDKTesting：作者端的 Swift SDK 與假 host；FlowMetalLibrary：編譯 shader 的 plugin；同步到 flow-module-sdk
│   ├── ModuleTools/             # FlowModuleFormat：manifest 與 .flowmodule 的讀取與驗證；FlowModuleCLI：作者的命令列工具 flow-module；EmbedSDKFiles：內嵌範本與 conformance 情境的 plugin
│   ├── ModuleUI/                # FlowModuleUI：模組 UI 契約（SwiftUI），模組與前端共用
│   └── UI/                      # FlowUI：SwiftUI 元件
├── Modules/                     # 實作；靜態連結（LGPL 函式庫除外）
│   ├── File/                    # FileSource
│   ├── Network/                 # HTTPSource：HTTP(S) MediaSource
│   ├── FFmpeg/                  # FFmpegDemuxer、FFmpegAudioDecoder、FFmpegSubtitleDecoder
│   ├── VideoToolbox/            # VTVideoDecoder
│   ├── Dav1d/                   # Dav1dVideoDecoder：AV1 軟解
│   ├── AVAudio/                 # AVAudioEngine AudioOutput
│   ├── CoreAudio/               # ExclusiveOutput：passthrough 的 Core Audio HAL 獨佔 AudioOutput
│   ├── Libass/                  # LibassRenderer：ASS 字幕渲染
│   ├── Effects/                 # Display Graph 節點：縮放器（依賴 Metal）
│   ├── GLSL/                    # FlowGLSL：GLSL 編譯為 MSL 與綁定資訊（glslang、SPIRV-Cross）
│   ├── UserShaders/             # FlowUserShaders：使用者 shader（.glsl、.metal）的節點
│   ├── VapourSynth/             # VSRuntime、VapourSynthFilterNode 協定、設定頁面；以 dlopen 載入使用者的 VS，同進程執行
│   ├── SVP/                     # SVP Manager 的 mpv IPC socket 與 vapoursynth.svp 節點類型（依賴 VapourSynth）
│   ├── External/                # InstalledModules、NativeModule、ExternalModuleInstaller：列出、安裝並載入 .flowmodule，把 C ABI 包成元件，崩潰的復原；FlowModuleConformance：conformance runner flow-module-conformance（AllocationCounter 計配置）；TestModules/ 為測試用的 C 與 SDK 模組
│   └── Metal/                   # Metal4DisplayRuntime（含 Frame Graph 的段）、MetalLayerPresenter、OffscreenPresenter
│       ├── Plugins/             # 建置期把 Shaders/*.metal 編譯為 <target>.metallib（Effects 共用）
│       └── Shaders/             # Include/Flow/ 為 Shader ABI（modules.md#metal）
├── SDK/                         # abi/：外部模組的 C ABI 正本 flow_module.h、layout 快照與 tools/dump-layout；conformance/：標準範例模組的規格 SPEC.md 與情境 scenarios/；rust/：Rust SDK（flow-module-sdk-sys、flow-module-sdk 與 SPEC 的範例 example）；swift-template/、<lang>/template/：flow-module init 的範本；copies.txt：正本與副本的清單（modules.md#sdk）
├── Vendor/                      # scripts/ 產生，不入庫：FFmpeg、FriBidi xcframework（LGPL，動態）、libass xcframework（含 FreeType、HarfBuzz，靜態）、dav1d xcframework（靜態）、glslang 與 SPIRV-Cross xcframework（靜態）、libsmb2 xcframework（LGPL，動態）、Licenses/；入庫的 Package.swift 宣告 FFmpeg 的 xcframework
├── community/                   # modules.json：Community Modules 的清單（modules.md#community-modules）
└── docs/
```

## 命名

資料夾與 package 以角色命名（`Core`、`UI`、`FFmpeg`），product 與 module 加 `Flow` 前綴（`FlowUI`、`FlowFFmpeg`），以免與 Apple framework 撞名。`Core`、`IntegrationTests`、`Vendor`（FFmpeg 的各 framework）、`ModuleSDK` 與 `ModuleTools` 以外皆為單一 library product `Flow<資料夾>`（`Metal` 另有供模組共用的 plugin product，`External` 另有 executable `flow-module-conformance`）；`ModuleSDK`、`ModuleTools` 的 product 以角色命名（`FlowModuleABI`、`FlowModuleSDK`、`FlowModuleSDKTesting`、`FlowModuleFormat`，plugin `FlowMetalLibrary`，執行檔 `flow-module`）。

## 分層

Core 的層即 `Sources/` 下的目錄，`check-deps.sh` 據此判定 target 所屬的層。

| 層 | 位置 | 可依賴 |
| --- | --- | --- |
| 契約 | `FlowMedia`、`FlowDiagnostics`、`FlowPlayerAPI`、`FlowSettingsAPI`、`FlowModuleAPI` | 契約 |
| Kernel | `FlowComponents`、`FlowGraph`、`FlowController`、`FlowSettings`、`FlowEngine`、`FlowModuleHost` | 契約、Kernel |
| 模組 UI 契約 | `ModuleUI`（`FlowModuleUI`） | `FlowModuleAPI`、`FlowPlayerAPI` |
| 模組 | `Modules/*` | 契約（`FlowSettingsAPI` 除外）、`FlowModuleUI`、runtime 模組、語言前端；`External` 另可用 `FlowModuleABI`、`FlowModuleFormat`；測試與 executable 另可用開發用 |
| 組裝 | `Composition` | 契約、Kernel、模組、`FlowModuleUI`；測試另可用開發用 |
| 前端 | `UI`、`MCP`、`Library` | `FlowMedia`、`FlowDiagnostics`、`FlowPlayerAPI`、`FlowSettingsAPI`；`UI` 另可用 `FlowModuleUI` |
| 模組 SDK 與工具 | `ModuleSDK`（`FlowModuleABI`、`FlowModuleSDK`、`FlowModuleSDKTesting`、`FlowMetalLibrary`）、`ModuleTools`（`FlowModuleFormat`、`FlowModuleCLI`） | 不依賴其他 package；`ModuleTools` 只用 Foundation、Security、MachO，`FlowModuleCLI` 另用 CryptoKit 與 `FlowModuleFormat` |
| 命令列 | `CLI`（`FlowCLI`、`FlowCLITool`） | 只用 Foundation，`flow` 因此不連結播放器；`FlowCLITool` 另可依賴 `FlowCLI` |
| App | `Apps/FlowMac` | 前端、`FlowCLI`、`FlowComposition`、`FlowMedia`、`FlowDiagnostics`、`FlowPlayerAPI`、`FlowSettingsAPI` |
| 開發用 | `FlowSampling`、`FlowTestSupport` | 契約（`FlowSettingsAPI` 除外）；App 不連結 |
| 工具 | `IntegrationTests`、`Benchmarks` | 不限；App 不連結 |

## 契約劃分

| target | 收錄 |
| --- | --- |
| `FlowMedia` | 媒體與時間：`Track`（`CodecID`、`VideoFormat`、`ChromaFormat`）、`ColorInfo`、`HDRMetadata`、色彩標準公式（`ColorPrimaries.rgbToXYZ`、`PerceptualQuantizer`）、`OutputColor`、`FrameGeometry`、`MediaTime`、`HostTime`／`HostClock`、`FrameRate`、`SeekMode` |
| `FlowDiagnostics` | Log、signpost、計數器（含 display runtime 回報的 `DisplayCounters`） |
| `FlowPlayerAPI` | 前端操作與讀取播放器：Command、Property、Event、統計、縮圖、按鍵綁定、內建名稱；登記它們的 `VocabularyRegistry` 與 `RegistrationError`；`FlowExternal` 也用的 `CatalogModule`、`ModuleUpdate`（模組看不到 `FlowSettingsAPI`） |
| `FlowSettingsAPI` | 前端讀寫使用者的設定檔：`UserSettings`、`SettingsListEntry`、`SettingsIssue`、`SettingsError`；安裝模組：`ModuleInstaller`；崩潰的提示：`CrashNotice`；模組看不到 |
| `FlowModuleAPI` | 實作間交換資料：`FlowModule`、擴充點協定、`ComponentRegistry`、`Packet`、`VideoFrame`、`VideoPixelFormat`、`StreamSpec`、`PCMFormat`、`DisplayPlan`、`SPSCRing`、`LatestMailbox`、`OutputTimeline`、`PacketTimeline`、`PixelBufferPool` |

- CoreVideo 只作 `CVPixelBuffer`／IOSurface 的不透明載體（與建立它們的 `PixelBufferPool`），只出現在 `FlowModuleAPI`；其餘契約不匯入 CoreVideo、CoreMedia、IOSurface。
- 同一概念分屬兩層時，`FlowMedia` 描述來源標示，`FlowModuleAPI` 描述資料平面排列：`ChromaFormat`／`ChromaSubsampling`、`AudioFormat`／`PCMFormat`。
- `FlowPlayerAPI` 看不到 `FlowModuleAPI`，統計以名稱字串回報資料平面格式（如 `PlayerStatistics.Video.pixelFormat`）。
- `SPSCRing`、`LatestMailbox` 放在 `FlowModuleAPI`，因為那是 Kernel 與模組唯一的共同依賴；模組之間不得互相依賴，故多個模組為履行契約共用的實作（`OutputTimeline`、`PacketTimeline`、`PixelBufferPool`）也放在這裡。
- 官方功能用 `FlowModuleAPI` 寫不出來即視為介面缺陷。

## 依賴方向

只能向下（`check-deps.sh` 讀這張圖檢查 Core 的 target）：

```
Apps → {FlowUI, FlowMCP, FlowLibrary, FlowCLI, FlowComposition}
FlowComposition → {FlowModuleHost, FlowEngine, FlowSettings, FlowController, FlowComponents, FlowModuleUI, Modules/*}
FlowUI → FlowModuleUI → FlowModuleAPI
{FlowUI, FlowMCP, FlowLibrary} → FlowPlayerAPI
{FlowUI, FlowLibrary} → FlowSettingsAPI → FlowPlayerAPI
FlowModuleHost → FlowComponents
FlowEngine → {FlowGraph, FlowComponents, FlowController}
FlowSettings → {FlowController, FlowSettingsAPI}
{FlowGraph, FlowComponents} → FlowModuleAPI → FlowPlayerAPI → {FlowMedia, FlowDiagnostics}
{FlowController, FlowSettings, FlowEngine, FlowModuleHost} → FlowDiagnostics
FlowController → FlowPlayerAPI
{FlowSampling, FlowTestSupport} → FlowModuleAPI
Modules/* → {FlowModuleAPI, FlowDiagnostics, FlowModuleUI}
FlowExternal → {FlowModuleABI, FlowModuleFormat, FlowMetal}
FlowModuleConformance → {AllocationCounter, FlowExternal, FlowMetal, FlowModuleABI, FlowModuleFormat, FlowTestSupport}
```

- `FlowModuleAPI` 依賴 `FlowPlayerAPI` 只為 `ModuleContext.player` 與 `vocabulary`：模組經它們使用與登記 Command／Property。
- `FlowEngine`、`FlowSettings` 只經協定使用 `FlowController`：`PlayerSession` 依賴 `PlayerBackend`，`SettingsFile` 依賴只能套用設定的 `SettingsSink`，都不依賴 `PlayerController`。
- 模組另可依賴 vendored 函式庫、runtime 模組（實作 runtime 的模組，如 `FlowMetal`、`FlowVapourSynth`）與語言前端（不依賴任何 Flow target 的模組，如 `FlowGLSL`），不得依賴 Kernel 與其他模組；測試以 `RecordingComponentRegistrar` 記錄註冊。
- `ModuleSDK`、`ModuleTools` 不依賴其他 package，第三方模組的作者不需 Flow 即可建置；Flow 的 target 中只有載入外部模組的 `FlowExternal` 依賴它們，且只依賴 `FlowModuleABI` 與 `FlowModuleFormat`；conformance runner `FlowModuleConformance` 另以 `ModuleTools` 的 plugin `EmbedSDKFiles` 內嵌情境。`ModuleSDK` 的 `Package.swift` 不用 `unsafeFlags`：SwiftPM 拒絕以版本引用含它的依賴。
- 前端與 App 只經 `PlayerAPI` 操作播放器（App 由 `FlowPlayer` 取得），統計經 `PlayerAPI.statistics`。前端之間互不依賴。例外：`FlowUI`、`FlowMCP`、`FlowLibrary` 的測試可依賴 `FlowController`，以真實 `PlayerController` 搭配 stub handler；`FlowUI` 的測試另可依賴 `FlowSettings`，以真實 `SettingsFile` 讀寫暫存資料夾。

## 邊界規則

### 匯入

- `Core/` 不得匯入 SwiftUI、AppKit、Network、Metal、VideoToolbox、AVFAudio、MediaPlayer、SwiftData 與 vendored C 函式庫；CoreVideo 見[契約劃分](#契約劃分)。需要 SwiftUI 的模組 UI 契約因此是 Core 以外的 `FlowModuleUI`（見 [Module UI](modules.md#module-ui)）。
- SwiftLint rule `core_banned_import`、`core_banned_link`、`frontend_contract_banned_import` 檢查。

### 公開範圍

- 模組只公開 `FlowModule` 型別，測試以 `@testable import`、同 package 的工具（`FlowModuleConformance`）以 `package` 存取其餘。例外：語言前端模組（`FlowGLSL`）不註冊元件，公開編譯 API；runtime 模組（`FlowMetal`、`FlowVapourSynth`）公開自己的節點協定與 runtime id，供依賴它的模組實作節點。
- 只有 Benchmarks 需要的型別（如 `FrameQueue`、`PlaybackClock`）以 `@_spi(Benchmark)` 開放，簽名只用契約型別；模組的內部型別（如 `SurfaceTextureCache`、`FrameReorder`）不開放，Micro 經模組的 probe（如 `TextureCacheProbe`、`FrameReorderProbe`）量測，內部型別與其框架不必 `public import`；probe 只在 `Metrics` trait 編譯，App 不含；`FlowPlayer` 以此開放指定模組與必要元件的 init、額外 presenter 與 `PresentationSurface`，不暴露 `ComponentStore`、display runtime 與 `PlayerSession`。
- App 與前端不得以 `@_spi`、`@testable` import。

### 檢查

- `Package.swift` 宣告依賴，explicit module build 把 import 限制在依賴閉包內；閉包含間接依賴（如 `FlowUI` 經 `FlowModuleUI` 可見 `FlowModuleAPI`），故 App 與前端的 import 另行檢查。
- `scripts/check-deps.sh` 依[分層](#分層)檢查各 manifest、`project.yml` 連結的 product、App 與前端的 import 與命名；Core 的每個 target 另只能依賴[依賴方向](#依賴方向)圖中它以下的 target（圖須列出每個 target），模組只能依賴 runtime 模組與語言前端（`FlowExternal` 另可依賴 `FlowModuleABI`、`FlowModuleFormat`），模組的測試與 executable（App 不連結的工具，如 `FlowModuleConformance`）另可依賴開發用，`ModuleSDK`、`ModuleTools` 不依賴其他 package、`ModuleSDK` 不用 `unsafeFlags`。先以違規的例子自我測試各規則，含只給模組、`FlowUI` 與組裝的 `FlowModuleUI`（App 不得匯入），以及 `FlowUI` 不得匯入 `FlowModuleAPI`。
- 所有 target 啟用 `MemberImportVisibility`、`ExistentialAny`、`InternalImportsByDefault`（公開 API 用到的型別才 `public import`，vendored C 型別因此出不了公開 API），警告視為錯誤；`scripts/check-settings.sh` 確認各 `Package.swift` 與 `project.yml` 一致。

## 最佳化等級

Release 預設 `-O`。不在資料平面（見[執行緒分級](engine.md#執行緒分級)）的 `FlowUI`、`FlowMCP`、`FlowLibrary`、`FlowCLI`、`FlowController`、`FlowSettings`、`FlowSettingsAPI`、`FlowModuleHost` 改以 `-Osize`（`unsafeFlags`，只在 release），主執行檔小約 0.1 MB；它們最頻繁的工作是每 0.25 秒更新一次 `playback.position`。`FlowComposition`、`FlowModuleUI`、`FlowModuleFormat` 與 App target 以 `-Osize` 反而不變或變大，維持 `-O`；`FlowModuleFormat` 由 `FlowExternal` 帶入、連結在 `FlowEngine` 之前，以 `-Osize` 也會違反下述 link 順序。資料平面的 target 不得改用 `-Osize`。

Xcode 把每個 package target 預連結成一個 `.o`，預設把 hidden 的 weak symbol 轉為 local，各模組相同的泛型特化便各留一份。`scripts/build.sh` 與 `scripts/bench.sh size` 以 `KEEP_PRIVATE_EXTERNS=YES` 建置讓它們合併，主執行檔小約 0.1 MB。Linker 保留 link 順序中的第一份，故 `FlowComposition` 先列 `-O` 的依賴，依賴 `-Osize` target 的（如 `FlowEngine`）會把它一併帶入、列在 `-O` 的最後，資料平面不會呼叫到 `-Osize` 編出的版本；`bench.sh size` 以 `scripts/check-link-order.sh` 檢查 link map。

`FlowFFmpeg`、`FlowVideoToolbox`、`FlowDav1d`、`FlowLibass`、`FlowExternal`、`FlowCoreAudio` 在 release 以 `-disable-reflection-metadata` 編譯：欄位指向 C struct 的型別會把整串 C 型別的反射資訊與 metadata 拉進主執行檔，拿掉後小約 92 KB，函式的機器碼不變。這些模組的型別在 `String(describing:)`、`Mirror` 與 release 的除錯器中只剩型別名，錯誤型別須實作 `CustomStringConvertible`。`FlowVapourSynth` 不加：SwiftUI 以反射資訊找 view 的 `@State`、`@Environment`，它有設定頁面（約 16 KB）。

契約與值型別預設只有 `Equatable`；要當 `Set`、`Dictionary` 的 key 或 SwiftUI 的 identity 時才加 `Hashable`，每個型別的雜湊約 0.5～1.6 KB。

Log 與控制平面的 signpost 經 `FlowDiagnostics` 的非 inline 函式發出（`Logger.publish`、`Logger.failure`、`FlowSignpost.beginControl`／`endControl`）：`Logger` 與 `OSSignposter` 的插值在每個呼叫點各展開約 0.5～1.5 KB。資料平面上呼叫它們的錯誤處理標 `@inline(never)`，以免變小後被 inline 進每個封包都會執行的迴圈。

## C 函式庫

- C 型別與指標只留在使用它的模組，跨界只用 `FlowModuleAPI` 型別。FFmpeg 的 xcframework 由 `Vendor/Package.swift` 宣告，`FlowFFmpeg` 與 `FlowVideoToolbox`（只用 H.264／HEVC parser）共用：SwiftPM 不允許兩個 package 宣告同一個 binary target。只有一個模組使用的 xcframework（libass、FriBidi、dav1d、glslang、SPIRV-Cross、libsmb2）由該模組的 `Package.swift` 宣告；SwiftPM 把各靜態 xcframework 的 headers 複製到同一個 `include/`，故 dav1d 的 module map 放在 `dav1d/` 子目錄，不與 libass 的衝突。
- 同一模組的元件可辨識自己的 `Packet.owner` 並共用 C 物件（如音訊解碼器借出 demuxer 的 `AVBufferRef`），但只為省配置或拷貝：輸出只依契約欄位。
- `AVPacket`、`AVFrame` 在 `Factory.make` 或 `init` 配置一次，以 `av_packet_unref`／`av_frame_unref` 重用，於 `deinit` 釋放。FFmpeg 每次呼叫仍配置資料 buffer，故只在吞吐級執行緒處理（見[執行緒分級](engine.md#執行緒分級)）。
- `withUnsafe*` 的指標不得逃出 closure；長期使用的記憶體自行 `allocate` 並指定擁有者。
- C callback 用 `@convention(c)`，以 `Unmanaged.passUnretained(self).toOpaque()` 傳 context；擁有者可能比 C 端先死時用 `passRetained`，拆除時 `release()`。
- C callback 跑在函式庫自己的執行緒：依其分級，不得阻塞，不碰 actor 狀態。
- 第三方原始碼除了 `scripts/ffmpeg-hls.patch` 不修改：libavformat 的 hls demuxer 只開內建 protocol 的 URL，Flow 不內建 protocol（I/O 皆經模組），故讓它在呼叫端自訂 I/O（`AVFMT_FLAG_CUSTOM_IO`）時接受 `http`、`https`、`file` URL。`scripts/build-ffmpeg.sh` 套用，升級 FFmpeg 後套不上即停止；修改的檔案標有說明（見 [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)）。
