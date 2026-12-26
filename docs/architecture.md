# Flow 架構

> 範圍：macOS
> 定位：專為 Apple Silicon 最佳化的原生影片播放器，結合「播放引擎 + 影像處理框架 + 可替換模組」。

細節分為：

- [`architecture/packages.md`](architecture/packages.md)：套件劃分、分層、契約劃分、依賴方向、邊界規則與 C 函式庫橋接
- [`architecture/engine.md`](architecture/engine.md)：播放引擎，含執行緒與熱路徑分級、核心協定、zero-copy、時鐘與 Seek
- [`architecture/rendering.md`](architecture/rendering.md)：Display Graph 與渲染實作
- [`architecture/modules.md`](architecture/modules.md)：模組模型與 Module API
- [`architecture/player-api.md`](architecture/player-api.md)：Command／Property 系統與平台整合
- [`architecture/audio.md`](architecture/audio.md)：音訊輸出
- [`architecture/subtitles.md`](architecture/subtitles.md)：字幕

---

## 設計目標與原則

- 目標：見 [`requirements.md`](requirements.md)。
- 原則：見 [`AGENTS.md`](../AGENTS.md#principles)。
- **核心／模組邊界**：核心決定幀「怎麼流」（執行緒、佇列、時鐘、generation、何時處理與丟棄）；模組決定幀「長什麼樣」（解析、解碼、像素變換、GPU 編碼、輸出）。核心只把幀當不透明的 IOSurface-backed `CVPixelBuffer` 搬運，不讀寫內容。

---

## 技術選型

| 層級              | 選擇                                                                         | 模組                         | 理由                                                         |
| ----------------- | ---------------------------------------------------------------------------- | ---------------------------- | ------------------------------------------------------------ |
| 語言              | Swift、Metal Shading Language、少量 C（vendored 橋接）                       | —                            | C 只用於 vendored 函式庫邊界                                 |
| 最低系統          | macOS 26（以 Xcode 27 建置）                                                 | —                            | 可直接使用 Metal 4、新版 SwiftUI；免去大量 `#available` 分支 |
| 容器解析（Demux） | FFmpeg `libavformat`（LGPL，動態連結），只啟用所需元件，協定全關；格式見 [`codecs.md`](codecs.md#檔案格式) | `FlowFFmpeg` | 擴充容器只需開啟元件；精簡元件以縮小體積與攻擊面 |
| 網路來源          | URLSession（HTTP(S)、WebDAV，range 請求）；libsmb2（SMB，行程內，LGPL，動態連結）；不用 FFmpeg 的協定；見 [Network](architecture/modules.md#network) | `FlowNetwork` | 系統的 TLS、proxy 與 HTTP/2；SMB 不掛載；讀取可逾時與中斷 |
| 視訊解碼          | VideoToolbox 硬解（VP9 經 supplemental decoder；AV1 限有 AV1 硬解的晶片），`libavcodec` 軟解為其備援；AV1 的備援為 dav1d（BSD，靜態）軟解；格式見 [`codecs.md`](codecs.md#影像) | `FlowVideoToolbox`、`FlowFFmpeg`、`FlowDav1d` | 硬解省電；硬解不支援的編碼由軟解補足                         |
| 音訊解碼          | `libavcodec` + `libswresample`；格式見 [`codecs.md`](codecs.md#音訊)            | `FlowFFmpeg`                 | 軟解涵蓋常見編碼，並重取樣到輸出格式                         |
| 字幕解碼          | `libavcodec`，文字字幕轉為 ASS 事件；格式見 [`codecs.md`](codecs.md#字幕)        | `FlowFFmpeg`                 | 涵蓋多數字幕格式並統一為 ASS，renderer 只需處理一種文字格式  |
| 字幕渲染          | libass（含 FreeType、HarfBuzz，靜態；FriBidi 動態），字型經 Core Text            | `FlowLibass`                 | ASS 渲染的事實標準，完整支援特效與內嵌字型                   |
| 持久化            | SwiftData，store 位置明確指定                                                | `FlowLibrary`                | 播放紀錄；store 在 App 自己的資料夾，不與其他 App 共用        |
| 音訊輸出          | AVAudioEngine（`AVAudioSourceNode`），最多雙聲道；passthrough 為 Core Audio HAL 獨佔（hog mode） | `FlowAVAudio`、`FlowCoreAudio` | 系統整合（裝置切換、保持音高的變速）；burst 須不經混音原樣送出 |
| GPU               | Metal 4（`MTL4CommandQueue`、Argument Table）                                | `FlowMetal`                  | 低開銷提交                                                   |
| UI                | SwiftUI；影片顯示層由 App 以 `NSViewRepresentable` 包 `CAMetalLayer` view    | `FlowUI`、`FlowMetal`、App   | 顯示層需要精準控制                                           |
| Shader            | 內建 MSL，建置期編譯為 metallib                                              | `FlowMetal`                  | 執行期零編譯成本                                             |
| 使用者 Shader     | mpv 相容 GLSL（glslang → SPIR-V → SPIRV-Cross 轉 MSL，靜態）或 MSL，執行期以 `MTL4Compiler` 編譯並快取 | `FlowGLSL`、`FlowUserShaders` | GLSL 沿用 mpv 生態，MSL 可用 Metal 專屬功能 |
| 模組              | 內建為第一方、靜態連結；皆 in-process，外部模組經 `ExternalModule` 加入        | `Modules/*`                  | 完整 SwiftUI、熱路徑零開銷                                   |
| 建置              | Xcode 專案（XcodeGen）+ 本地 Swift Packages；vendored 函式庫以 XCFramework 提供 | —                         | 模組邊界清楚、可單獨測試                                     |
| 發行              | GitHub Release + Homebrew Cask（`flow-module` 為 formula），見 `.agents/skills/release/` | —                            | 不受沙盒與審查限制                                           |

> **授權**：本體為 Apache-2.0。LGPL 元件（FFmpeg、FriBidi、libsmb2）以動態 framework 隨附，其餘靜態連結；清單與履行方式見 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md)。開源授權不含編解碼器專利，專利敏感格式優先交由 VideoToolbox。

---

## 系統總覽

### 結構

```mermaid
flowchart TB
    subgraph App["App 與前端"]
        UI[FlowUI<br/>播放控制]
        Platform[平台整合<br/>Now Playing／MCP／快捷鍵]
        Lib[FlowLibrary<br/>播放紀錄]
    end

    subgraph Asm["組裝層"]
        Root[FlowComposition<br/>composition root]
    end

    subgraph Core["核心：契約 + Kernel"]
        Cmd[FlowController<br/>PlayerAPI 實作]
        Set[FlowSettings<br/>settings.json／input.conf]
        Engine[FlowEngine<br/>狀態機／執行緒／時鐘／元件選擇]
        Graph[FlowGraph<br/>Frame／Display Graph 編譯]
        Host[FlowModuleHost<br/>啟用／停用]
        Components[FlowComponents<br/>已註冊實作與撤銷]
        API[[FlowModuleAPI<br/>擴充點協定]]
        PAPI[[FlowPlayerAPI<br/>PlayerAPI／Command／Property／Event]]
        SAPI[[FlowSettingsAPI<br/>UserSettings]]
        Shared[[FlowMedia／FlowDiagnostics<br/>媒體值型別／Log、Signpost、計數器]]
    end

    subgraph Mods["模組：實作"]
        Media[MediaSource／Demuxer<br/>File、Network、FFmpeg]
        Dec[Decoder<br/>VideoToolbox、FFmpeg、Dav1d]
        RT[DisplayRuntime<br/>Metal4]
        Out[Presenter／AudioOutput<br/>Metal、AVAudio]
        Sub[SubtitleRenderer<br/>Libass]
    end

    MUI[[FlowModuleUI<br/>模組的 view]]

    UI --> PAPI
    UI --> MUI
    MUI --> API
    Mods -.->|註冊 view| MUI
    Platform --> PAPI
    Lib --> PAPI
    UI --> SAPI
    SAPI --> PAPI
    Set -.->|實作| SAPI
    Cmd -.->|實作| PAPI
    API --> PAPI
    PAPI --> Shared
    App --> Root
    Root --> Host
    Root --> Engine
    Root --> Set
    Set -->|套用| Cmd
    Engine -->|註冊 handler| Cmd
    Engine --> Graph
    Engine -->|選擇| Components
    Engine -->|呼叫| API
    Graph -->|產生 FramePlan 與 DisplayPlan| API
    Host -->|註冊| Components
    Components --> API
    Mods -.->|實作| API
```

### 資料流

```mermaid
flowchart LR
    Src[MediaSource] --> Dmx[Demuxer] --> PR((PacketQueue))
    PR --> VD[VideoDecoder] --> FS((FrameSink)) --> FQ((FrameQueue)) --> DP[DisplayPipeline] --> Pr[Presenter]
    FS -.->|有 Frame Graph 時| Root((RootFrameQueue)) --> Seg[Frame Graph 段<br/>FrameRuntime] --> FQ
    PR --> AD[AudioDecoder] --> AR((PCMBuffer)) --> RS((AudioRenderSource))
    PR --> SDec[SubtitleDecoder] --> SR[SubtitleRenderer] --> OQ((OverlayQueue)) --> DP
    AO[AudioOutput] -->|拉樣本、回報時間戳| RS --> Sync((SyncController)) --> Clk((Clock))
    Pr -->|vsync| DP
    Clk -->|選幀的媒體時間| DP
```

> 圓形為核心擁有的佇列、時鐘與介面實作；方框為模組實作的介面。`render.frame-nodes` 編譯出段時，解碼器改寫入根佇列，由 Frame Graph 的段寫入 `FrameQueue`（見 [Frame Graph](architecture/rendering.md#frame-graph)）。

---

## 可觀測性與測試

### 可觀測性

- Logger、signpost 與計數器定義於 `FlowDiagnostics`，模組與前端皆可使用。
- `os.Logger`：subsystem 固定為 `Flow`，category 依階段（`engine`、`demux`…）或模組名稱（`FlowLog`）。訊息以 `Logger.publish`、`Logger.failure` 組成公開字串後發出（見[最佳化等級](architecture/packages.md#最佳化等級)）；預設不記錄的 `.debug` 與含私人資料（如檔案路徑，`privacy: .private`）的訊息才直接以 `Logger` 插值。
- `FlowSignpost`：資料平面的 demux、decode、audio decode、render 為 interval，present 為 event，以不配置記憶體的 `os_signpost` 發出（`OSSignposter` 每個 interval 配置 3 次）；控制平面的 load、seek、模組啟用、元件建立、音訊啟動、縮圖、載入前查詢播放紀錄為 `OSSignposter` interval（經 `FlowSignpost.beginControl`／`endControl`），App 收到要開啟的檔案（open）與影片 view 進入視窗（window）為 event（`eventControl`），可直接在 Instruments 分析。
- **統計**：`PlaybackStatistics`（顯示、丟棄、隱藏、延遲幀、underrun、呈現延遲）與 runtime 經 `DisplayConnection.statistics` 回報的計數（提交、略過、pass 數、GPU 時間）為原子計數器，核心彙整為 `PlayerStatistics`，另附選用的實作與格式協商結果；前端、模組與 Benchmarks 都經 `PlayerAPI.statistics` 讀取（見[統計](architecture/player-api.md#統計)）；統計只觀測、不影響行為，呈現延遲讀自選幀用的 `PresentationLatencyEstimator`；zero-copy 與暫停計數器見 [`benchmark.md`](benchmark.md#zero-copy) 與[暫停、首幀、pacing](benchmark.md#暫停首幀pacing)。
- **統計 OSD**（同 mpv 的 stats；Property `window.statistics`，預設綁定 `i cycle window.statistics`）：`FlowUI` 的 `StatisticsOverlay` 只經 `PlayerAPI.statistics` 讀取，列出選用的實作、格式協商結果（來源色度與位元深度、解碼輸出排列、是否為原生排列）、色彩參數、HDR metadata、顯示輸出格式與 EDR、pass 數與 GPU 時間、丟棄／延遲／略過幀、呈現延遲、同步模式（`display-resample` 時另列每幀 vsync 數與影片、音訊的速度修正）、解碼 surface、音訊 underrun，有 Frame Graph 時每段一列（節點、每幀耗時與重定時後的幀率，或 bypass 原因）、略過的項目與預讀幀數，以及 Display Graph 每個執行的節點一列（hook、所在 pass 與兩次讀取間其 pass 的每幀 GPU 時間，與內建步驟同一 pass 者標示）；沒有作用的項目（如 hook 未觸發的使用者 shader）與逾時 bypass 的節點也列出原因；模組未被選用的節點（如 `render.scale` 未選的縮放器）、已關閉的項目，與有其他節點改變畫面的項目所略過的節點不列。
    - **讀取頻率**：顯示時每秒讀一次，內容不變（如暫停）時不重繪；隱藏或未開啟媒體時不建立 view、不讀取，播放熱路徑沒有任何額外工作。
    - **計數**：丟棄、延遲、略過幀與 underrun 自顯示 OSD 或開啟檔案起算；GPU 時間為兩次讀取間完成幀的平均，期間沒有完成的幀時取最近一幀。

### 測試策略

- **單元測試**：時鐘（以虛擬時鐘驗證小誤差 slew、jitter 下讀值單調、大誤差重新同步、並行讀寫不撕裂；`SyncController` 的起播與暫停、seek 勝過過時的寫入）、`display-resample`（以虛擬時鐘模擬顯示器與 48 kHz 輸出裝置：24p@120Hz 每幀恰好 5 個 vsync、119.88 fps@120Hz 每幀 1 個、23.976p@60Hz 以 3:2 交替、音訊重取樣約 0.1%、25p@60Hz 為 `audio`；遲滯與 fault、略過的 callback、格線滑移、A/V 偏差收斂，與控制平面、音訊寫入時鐘的競爭）、`PCMResampler`（訊噪比、頻響、進出不丟不重複樣本）、備援 timer 與 monitor 的期限（虛擬時鐘）、音量、響度量測（BS.1770-4 係數與 EBU Tech 3341 的正弦波、閘）、佇列、狀態機、模組註冊與撤銷、Property 系統。
- **核心整合測試**：`FlowEngine`／`FlowGraph` 以 mock 模組跑完整生命週期（選擇、fallback、解碼器重設、seek、字幕軌與 overlay，Frame Graph 的落點、重定時、bypass 與 generation 競爭），不需 GPU 與 vendored 函式庫。Mock 統一放在 `FlowTestSupport`，不在各測試 target 複製；例外是 `FlowUI`、`FlowMCP` 不能依賴 `FlowModuleAPI`，各自以 `StubEngine`、`StubPlayer` 在 `PlayerController` 上註冊 stub handler。
- **模組測試**：只依賴自身與 `FlowTestSupport`，不依賴其他模組與 Kernel（註冊以 `RecordingComponentRegistrar` 驗證）；需要真實封包時以系統框架讀 fixture（如 VideoToolbox 測試用 AVFoundation passthrough）。跨模組路徑由 `IntegrationTests` 以真實模組搭配 mock 或 offscreen 輸出負責。
- **邊界檢查**：SwiftLint custom rule（`core_banned_import`、`core_banned_link`）確認 `Packages/Core` 未匯入 GPU／解碼 API 與 vendored C 函式庫；`scripts/check-deps.sh` 檢查依賴方向、Core target 所在的層目錄與模組間只依賴 runtime 模組（見[邊界規則](architecture/packages.md#邊界規則)）。
- **結構測試**：`Composition` 的測試以出貨的 player、真實解碼與 offscreen Metal 4 驗證 pass 數、zero-copy 與暫停、EOF 不工作（見[結構指標](benchmark.md#結構指標)）。
- **依能力跳過**：缺少硬體或環境能力的測試以所在 test target 的條件 trait 跳過並註明原因（如 `.requiresMetal4`、`.requiresVideoToolboxDecoder(for:)`、`.requiresHardwareVP9`、`.requiresCPUCounters`；VapourSynth、音訊輸出裝置、螢幕亦同），只看能力、不看是否在 CI，探測結果每個行程只算一次；Core 不得匯入 Metal、VideoToolbox，故不放在 `FlowTestSupport`。CI 的 GitHub 託管 runner 是 3 核的虛擬機：GPU 為 paravirtual、無 Metal 4，VideoToolbox 無 ProRes 422 HQ／4444，其 VP9 解碼會使同時進行的其他 session 失敗，讀不到 CPU 指令數與 cycles，未裝 VapourSynth；GPU 測試與 `StructureTests` 因此只在本機（pre-push）執行。`scripts/test.sh` 同時執行的測試行程不超過 CPU 數的一半，每個行程同時執行的測試不超過 CPU 數的 4 倍。
- **Metal validation**：`scripts/test.sh` 以環境變數開啟 Metal API 與 shader validation（`man MetalValidation`），涵蓋 Flow 與模組節點的 shader；越界、nil 紋理等錯誤寫到 stderr 並中止測試行程。出貨程式不開。錯誤在 command buffer 完成後才回報，行程結束前最後送出的工作可能漏報。
- **Golden**：`DisplayPlan` 與 `DisplayCost` 以 JSON 快照比對（`FLOW_UPDATE_GOLDEN=1` 更新），含 HDR 的輸出色彩；JSON 編碼在測試內，契約不含編碼；色彩轉換以 GPU 輸出對照參考值。
- **Fixture**：`scripts/make-fixtures.sh` 產生測試影片。
- **使用者 shader**：手寫 shader 經出貨的 player 畫出的幀與 mpv 的截圖比對（`scripts/make-shader-goldens.py` 產生，見 [UserShaders](architecture/modules.md#usershaders)）。
- **格式矩陣**：`Benchmarks/FormatMatrix` 以 ffmpeg 從同一張測試圖編出各編碼、像素格式、色彩空間、範圍、chroma 位置與容器的短片，經出貨的 player 在 offscreen 畫出同一幀，與由編碼前訊號算出的參考比較，合成一張總覽圖；每格標出是否支援（對照 [`codecs.md`](codecs.md)）、解析出的格式與色彩是否正確、渲染色差（CIEDE2000）與幀號。依近似表顯示的色彩（見[輸出色彩](architecture/rendering.md#輸出色彩)）標為 `approximated`，不算失敗。只報告，用法見 `main.swift` 開頭。
- **幀時間測試**：Playback 情境以 offscreen 虛擬 display link 的時間戳驗證 pacing：24p 與 119.88 fps 在 120 Hz 不重複幀（見[暫停、首幀、pacing](benchmark.md#暫停首幀pacing)）。
- **效能測試**：見 [`benchmark.md`](benchmark.md)。

---

## 架構決策

編號固定，不重排。

| #   | 決策                                                | 替代方案                                | 理由                                                                                            |
| --- | --------------------------------------------------- | --------------------------------------- | ----------------------------------------------------------------------------------------------- |
| 1   | 自建播放管線（FFmpeg demux + VT decode + Metal）    | 純 AVFoundation                         | AVFoundation 不支援 MKV／多數字幕／逐幀 GPU 處理管線；自建才能做到完整影像處理與擴充              |
| 2   | YUV→RGB 由 Graph 處理，不交給解碼器                 | VT 輸出 BGRA                            | 控制色彩精度、chroma 升取樣品質，並讓影像處理可存取原生 YUV                                     |
| 3   | 預設 `display-resample`，條件不符退回音訊時鐘       | 只用音訊時鐘／只用視訊時鐘              | 刷新率為幀率的整數倍或半整數倍時以微量重取樣換得無 judder 的 pacing（補幀尤其需要）；否則音訊連續優先，因人耳對不連續遠比對丟／重複幀敏感 |
| 4   | Frame Graph（自由排序）+ Display Graph（固定 hook）   | 單一固定 hook 圖／單一自由 DAG       | 與顯示無關的處理可任意排序並混用 runtime；依賴顯示參數的步驟固定、語意可預期                    |
| 6   | 資料平面不使用 actor                                | 全面 Swift Concurrency                  | 熱路徑需要可預測延遲，避免 executor 排程與 suspension 的抖動                                    |
| 7   | LGPL 元件動態連結                                   | 靜態連結／GPL 組態                      | 符合 LGPL 重新連結要求，與 Apache-2.0 本體相容                                                  |
| 8   | 核心只含介面與控制平面，所有實作皆為模組            | 核心內建預設實作                        | 實作可替換、可擴充；核心能以 mock 測試；官方實作與擴充走同一套介面                              |
| 9   | 使用者 shader 採 mpv 指示詞格式，本體可為 GLSL 或 MSL | 自訂格式／僅 GLSL／僅 MSL            | GLSL 沿用 mpv 生態現成 shader，MSL 免轉譯且可用 Metal 專屬功能；兩者共用 hook 語意與解析器      |
| 10  | 節點／runtime／語言前端分離                           | 每種語言自帶執行環境                 | 不同語言的節點同段執行，共用 command buffer、aliasing 與計時；新語言只需前端                    |
| 11  | 佇列、執行緒、時鐘歸核心                            | 由各實作自行管理                        | 生命週期與即時規則可由核心保證，實作不必重複造輪子                                              |
| 12  | 核心不抽象 GPU API                                  | 核心定義跨 API 的紋理／編碼器           | 抽象必然洩漏且破壞 zero-copy；核心只傳 `VideoFrame` 與 `DisplayPlan`，runtime 內用原生型別      |
| 13  | 本體採 Apache-2.0                                   | GPL／MPL-2.0／閉源                      | 與所有依賴相容、含貢獻者專利授權                                                                |
| 14  | 僅以 GitHub Release 與 Homebrew Cask 發行           | Mac App Store                           | 免 App Sandbox 與審查限制（任意檔案存取）；以 Developer ID + notarization 保障 Gatekeeper |
| 15  | Frame Graph 依 PTS 串流 pull                          | 依幀編號隨機存取（VapourSynth 模型） | 解碼器為 push、VFR／直播總幀數未知、seek 後幀編號無定義；隨機存取只在需要的 runtime 內轉換     |
| 16  | 逐像素步驟合併成單一 pass，只在取樣前切開           | 每個步驟一個 pass                       | 中間紋理讀寫是頻寬瓶頸，運算量不變；與 mpv／libplacebo 相同                                     |
| 17  | GPU 工作只用 compute                                | render pass／兩者並用                   | 驅動每行程 context 只付一種且最小（見 [DisplayRuntime](architecture/rendering.md#displayruntime)）；單一路徑；render 專屬功能皆有 compute 替代；代價為 drawable 失去無損壓縮 |
| 18  | drawable 尺寸、格式與色彩由 `FlowGraph` 決定，寫進 `DisplayPlan.Output`；核心以 `Presenter.apply` 交給 presenter，presenter 只套用，pipeline 只畫進符合的 drawable | Presenter 依來源自行決定；drawable 尺寸隨 view 立即改變，舊 plan 縮放後畫入 | 決策可由 golden 測試、各 presenter 一致；`DisplayTarget` 只描述螢幕，套用不會回頭觸發重新編譯；新 plan 生效前不以舊 plan 的幾何畫出錯位或變形的幀（見[輸出色彩](architecture/rendering.md#輸出色彩)、[視窗大小影響縮放的路線](architecture/rendering.md#視窗大小影響縮放的路線)） |
| 19  | HDR 預設由系統 compositor tone mapping：layer 標 PQ／HLG、帶 `EDRMetadata`，drawable 用 `rgb10a2Unorm` | Graph 自行 tone mapping 到 `rgba16Float` extended linear（以 `render.tonemap` 選用） | 不多 pass，drawable 頻寬為一半；跟隨系統亮度、參考模式與省電；`ToneMapping` 保證只由一方做 |
| 20  | 來源色度格式（`ChromaFormat`）與幀排列（`ChromaSubsampling`）分開型別 | 共用一個 enum，加 `.unsupported` case 或解析失敗回 `nil` | 型別保證不支援的來源無法被當成可排列的格式；來源可如實描述單色、4:1:1 與未知 |
| 21  | 解碼器輸出排列由 `FlowEngine` 依 runtime 宣告的集合協商（`support`／`make` 帶 `accepting`，同 FFmpeg `get_format`） | 解碼器自行決定，核心只在 `make` 後檢查是否在集合內 | 不支援在 `support` 就排除，不必先建立 session；有多種排列的解碼器（軟解）從集合中選；解碼器不需知道 runtime，新 runtime 只需宣告集合（見[解碼策略](architecture/engine.md#解碼策略)） |
| 22  | Presenter 與 `DisplayRuntime` 由核心依 `DisplayRuntime.accepts` 成對選擇；GPU 資源由 runtime 為每個 presenter 建立的 `DisplayConnection` 持有 | 核心分開選兩者、相容性隱含；presenter 持有 GPU 資源 | 不相容在 attach 時就換下一個，不到載入才失敗；presenter 不持有 GPU 資源，不同種類的 presenter 可各自配對 runtime；connection 由核心在控制平面最後釋放，等 GPU 不落在 Render 執行緒（見 [Runtime 介面](architecture/rendering.md#runtime-介面)） |
| 23  | 倍速是資料路徑的參數：`AudioOutput.setRate`、`flush` 只寫 atomic，time-stretch 在 render block 內 | 倍速時把 time-stretch 節點接進音訊圖，改圖時重啟引擎 | 重啟在藍牙裝置上耗時數百毫秒、丟掉已拉出的樣本並使時鐘倒退；速率 1 仍無額外成本（見[倍速](architecture/audio.md#倍速)） |
| 24  | `AudioOutput` 的啟停在序列 `DispatchQueue`（`Flow.AudioControl`），控制平面只寫期望狀態 | 在 main actor 同步呼叫；放進 actor | 裝置 IPC 不擋介面（藍牙 `start` 數百毫秒）；阻塞不佔 cooperative pool；連按自然合併（見[執行緒模型](architecture/engine.md#執行緒模型)） |
| 25  | `output` 是否寫出在編譯期由 `FlowGraph` 決定（`DisplayPlan.writesOutput`：有 `overlay` 且不只一個 pass）；runtime 照 plan 執行，不逐幀判斷 | plan 只標示「可重用」，由 runtime 依重繪頻率逐幀決定 | 結果像素相同，差別只在成本；編譯期決定使每次 `render` 的 pass 數與讀寫量是確定值，可由 golden 與 pass 數一致性驗證（[結構指標](benchmark.md#結構指標)），與 ADR 18 同樣讓決策集中在 `FlowGraph`、各 runtime 行為一致；單一 pass 時重算比讀回 `output` 省頻寬；`overlay` 步驟只在有 overlay 來源時存在，Minimal 不受影響（見 [Pass 切分](architecture/rendering.md#pass-切分)） |
| 26  | `CodecID` 為開放型別，名稱沿用 FFmpeg 的 codec descriptor 名稱 | Flow 自訂的封閉 enum | 外部模組需要開放的命名空間；內建 demuxer 必須無損傳遞編碼識別；作者能用 `ffprobe` 直接對照（見[核心協定](architecture/engine.md#核心協定)） |
| 27  | 節點以清單編輯：節點類型加實例的單一模型，Frame Graph 與 Display Graph 各一份實例清單，使用者 shader 為使用者資料夾提供的 Display 類型；單選 hook 為選單，另有唯讀的流程清單 | 連線式節點圖；畫出內建節點、只開放中間；使用者 shader 專屬清單與全域參數；一份混合兩張圖的清單 | 兩張圖皆為鏈或固定 hook，連線的自由度不存在；內建步驟隨來源出現或消失，畫成固定節點會誤導；來源不同不改變語意，模組與使用者 shader 共用參數、統計與 bypass，核心契約不留專屬欄位；兩份清單對應兩張圖的順序語意（ADR 4），加入 Display 實例不重建 Frame Graph；清單即物件陣列 Property，可經設定檔與 MCP 操作（見[節點類型與參數](architecture/rendering.md#節點類型與參數)） |
| 28  | VapourSynth 與 Flow 同進程（`dlopen`），整個 App 停用 library validation | XPC service helper，只有 helper 停用 library validation | 實作最簡：不需 helper target、IPC 與另一份簽章；像素複製次數相同（VS 不能匯入外部記憶體，兩者皆為每邊界 2 次），IPC 與行程的固定開銷本來就小；代價為崩潰無法隔離、全域狀態可能衝突、Python 無法卸載（見 [VapourSynth](architecture/modules.md#vapoursynth)） |

---

## 主要風險

| 風險                           | 影響                             | 緩解                                                                                                 |
| ------------------------------ | -------------------------------- | ---------------------------------------------------------------------------------------------------- |
| 介面邊界劃分不當               | 實作被迫繞過介面、或介面過度抽象 | 介面無 ABI 承諾，可隨時重構；官方功能用 `FlowModuleAPI` 寫不出來即視為介面缺陷；`FrameRuntime` 以 `VSRuntime` 與 `Metal4DisplayRuntime` 兩個實作驗證 |
| 藍牙／AirPlay 輸出延遲回報不準 | A/V 失步                         | 延遲隨裝置變更重新查詢                                                                               |
| FFmpeg 安全性（畸形檔案）      | 崩潰／漏洞                       | 跟進上游安全修正、只啟用需要的 demuxer／decoder、協定全關                                            |
| 節點或使用者 shader 拖垮效能   | 卡頓／丟幀                       | 抽樣量測各 pass 的 GPU 時間，持續比一幀顯示得久即 bypass 該節點並稍後自動再試，播放不中斷（見[編譯](architecture/rendering.md#編譯)） |
| 整個 App 停用 library validation | 可載入非同 Team ID 簽章的 dylib，對 dylib 注入的防護變弱 | 仍啟用 hardened runtime（不接受 `DYLD_*` 環境變數）；只 `dlopen` 使用者設定或 Homebrew 的 VapourSynth，與使用者安裝（或以 `--module` 指定）的第三方模組 |
| 第三方模組同進程執行 | 崩潰、卡住、以 Flow 的權限存取資料 | 安裝前確認並說明權限；載入中崩潰自動停用、執行中崩潰經 MetricKit 提示停用、連續崩潰時提示安全模式（見[復原](architecture/modules.md#復原)） |
| 授權違規（依賴、內建 shader）  | 無法散布                         | 新增前依 `THIRD_PARTY_NOTICES.md` 審查；禁止 GPL（附例外允許以其他條款散布者除外，如 glslang 的 Bison-exception-2.2）、AGPL、非商用；內建 shader 與移植程式碼限寬鬆授權；libplacebo、mpv 只作行為參考，不移植程式碼 |
