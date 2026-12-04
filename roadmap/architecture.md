# Flow 架構：未實作

> 尚未實作的架構設計與待決策項目。章節標題與 `docs/` 對應文件一致；功能完成時，在同一個 commit 把段落搬到 `docs/`，改寫成現況。

## 待決策

### MetalFX 時序升頻是否作為 Frame Graph 節點

- 背景：MetalFX 只有時序升頻（`MTLFXTemporalScaler`）不違反 ADR 17 且可用於影片（見 [DisplayRuntime](#displayruntime)「只用 compute」），可作為時間窗為前 1 幀的 Frame Graph 節點。
- 輸入缺口：
  - 運動向量：VideoToolbox 不輸出解碼器的運動向量，須自行計算光流（kernel 或 Vision），增加 GPU 或 ANE 負載。
  - 深度：給常數深度。
  - Jitter：影片幀沒有次像素 jitter，失去時序累積細節的主要來源，可能只剩穩定與抗鋸齒效果。
  - 場景切換：須偵測並設 `shouldResetHistory`。
- 成本：在 Frame Graph 升頻到輸出尺寸會放大預讀記憶體，且隨顯示尺寸重新編譯；Metal 4 版另用 machine learning encoder，是否多配置一種 GPU context 未量測。
- 決定前先實驗：畫質須明顯優於 kernel 縮放器與 Core ML 超解析（AI-01）才採用。

---

## 技術選型

現況見 [`docs/architecture.md`](../docs/architecture.md#技術選型)。

| 層級         | 選擇                                                                                      | 模組                                          | 理由                                                                |
| ------------ | ----------------------------------------------------------------------------------------- | --------------------------------------------- | ------------------------------------------------------------------- |
| 容器解析     | 啟用 MPEG-PS 等 demuxer 與串流協定                                                        | `FlowFFmpeg`                                  | 支援幾乎所有容器與串流協定                                          |
| 視訊解碼     | VideoToolbox 硬解 AV1，dav1d 為其備援                                                     | `FlowVideoToolbox`                            | 有 AV1 硬解的晶片（M3 起）省電，8K AV1（PERF-03）                   |
| 音訊解碼     | AudioToolbox（AC-3、E-AC-3 等改由系統解碼）                                               | `FlowAudioToolbox`                            | 專利敏感格式優先交由系統                                            |
| 音訊輸出     | 空間音訊／多聲道                                                                          | `FlowAVAudio`                                 | AirPods 空間音訊                                                    |
| 字幕         | 點陣字幕：`libavcodec` 解碼為 RGBA                                                         | `FlowFFmpeg`                                  | 與文字字幕共用解碼路徑                                              |
| Dolby Vision | libdovi（RPU 解析）+ 自製 Metal reshaping／tone mapping                                    | `FlowDolbyVision`                             | 硬解只給 base layer，需要自行套用 RPU                               |
| 神經網路     | Core ML（ANE 優先，GPU 備援），輸入輸出為 IOSurface-backed `CVPixelBuffer`                | `FlowCoreML`                                  | ANE 省電且不佔 GPU；zero-copy                                       |

> **授權**：libsmb2 同 FFmpeg 為 LGPL，以動態 framework 隨附。

---

## 系統總覽

現況見 [`docs/architecture.md`](../docs/architecture.md#系統總覽)。

### 結構

在現況的結構上新增媒體庫與其他模組：

```mermaid
flowchart TB
    subgraph App["App 與前端"]
        UI[FlowUI<br/>播放控制／媒體庫／設定]
        Platform[平台整合<br/>App Intents]
    end

    subgraph Asm["組裝層"]
        Root[FlowComposition<br/>composition root]
    end

    subgraph Core["核心：契約 + Kernel"]
        Cmd[FlowController<br/>PlayerAPI 實作]
        Set[FlowSettings<br/>settings.json／input.conf]
        Engine[FlowEngine<br/>狀態機／執行緒／時鐘／元件選擇]
        Graph[FlowGraph<br/>Frame／Display Graph 拓撲]
        Host[FlowModuleHost<br/>啟用／停用]
        Components[FlowComponents<br/>已註冊實作與撤銷]
        API[[FlowModuleAPI<br/>擴充點協定]]
        PAPI[[FlowPlayerAPI<br/>PlayerAPI／Command／Property／Event]]
        SAPI[[FlowSettingsAPI<br/>UserSettings]]
        Shared[[FlowMedia／FlowDiagnostics<br/>媒體值型別／Log、Signpost、計數器]]
    end

    subgraph Mods["模組：實作"]
        Media[MediaSource／Demuxer<br/>File、FFmpeg、Network]
        Dec[Decoder<br/>VideoToolbox、Dav1d、FFmpeg]
        RT[NodeRuntime<br/>Metal4、VapourSynth、CoreML]
        Nodes[Node／前端<br/>Effects、GLSL、UserShaders、DolbyVision]
        Out[Presenter／AudioOutput<br/>Metal、AVAudio、CoreAudio]
        Sub[Subtitle<br/>Libass、FFmpeg（點陣）]
    end

    MUI[[FlowModuleUI<br/>模組的 view]]

    UI --> PAPI
    UI --> MUI
    MUI --> API
    Mods -.->|註冊 view| MUI
    Platform --> PAPI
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
    Graph -->|產生分段與 DisplayPlan| API
    Host -->|註冊| Components
    Components --> API
    Mods -.->|實作| API
```

---

## 套件劃分

現況見 [`docs/architecture/packages.md`](../docs/architecture/packages.md)。

### 目錄

新增的 package、target 與模組：

```
Flow/
├── Packages/
│   ├── Core/
│   │   └── Kernel/
│   │       ├── FlowGraph/       # 另含 Frame Graph 的預讀深度與記憶體上限
│   │       └── FlowEngine/      # 另含 Governor
│   ├── Library/                 # 另含媒體庫
│   └── UI/                      # 另含操作回饋 OSD
├── Modules/
│   ├── External/                # FlowExternal：載入外部模組、adapter、安裝、復原
│   ├── FFmpeg/                  # 另含 HLS、點陣字幕解碼與渲染
│   ├── AudioToolbox/            # AudioToolbox AudioDecoder
│   ├── Network/                 # SMB（libsmb2）／WebDAV／HTTP MediaSource
│   ├── Metal/                   # 另含 fallback 節點
│   ├── DolbyVision/             # libdovi RPU 解析 + reshaping 節點（依賴 Metal）
│   ├── Effects/                 # 去色帶、去交錯、動態 tone mapping（縮放器見 docs/architecture/modules.md#effects）
│   └── CoreML/                  # CoreMLRuntime、神經網路超解析／降噪節點
├── Vendor/
│   ├── libsmb2.xcframework      # LGPL，動態；僅 FlowNetwork 使用
│   └── libdovi.xcframework
└── community/modules.json       # Community Modules 清單（見外部模組）
```

### 分層

- **`FlowExternal`**：模組的依賴之外，另可依賴 `FlowModuleABI` 與 `FlowModuleFormat`。資料平面的 adapter 為 `-O`，控制平面（JSON 轉換、安裝、復原）另成 `-Osize` 的 target。


---

## 播放引擎

現況見 [`docs/architecture/engine.md`](../docs/architecture/engine.md)。

### 核心協定

```swift
public protocol VideoDecoder: AnyObject {
    // 播放落後時由 `FlowEngine` 在 Video decode 執行緒設定；不支援者可忽略
    var skip: DecodeSkip { get set }   // .none / .nonReference
}

public struct VideoFrame: @unchecked Sendable {
    // 逐幀動態 metadata；靜態的在 VideoFormat.hdr
    public let dynamicHDR: DynamicHDRMetadata?   // DV RPU、HDR10+（VID-07）
}
```

- **HLS**：屬 demux 層，無法以單一 `MediaSource` 的位元組 offset 表達。playlist 以 `MediaSource` 開啟並經 `probe` 辨識，demuxer 再經 `MediaOpener` 開啟 variant playlist 與 segment；網路 I/O 仍由 `FlowNetwork` 的 HTTP `MediaSource` 負責。`FlowFFmpeg` 以 libavformat 的 HLS demuxer 實作，經 `AVFormatContext.io_open` 接上 `MediaOpener`。直播時總時長未知（見 [Frame Graph](../docs/architecture/rendering.md#frame-graph)）。
- **顯示幾何**：逐幀變化時由 Display Graph 依 `VideoFrame.geometry` 逐幀套用。
- **生命週期**：

  | 階段  | 方法                   | 執行緒               | 規則                           |
  | ----- | ---------------------- | -------------------- | ------------------------------ |
  | 重設  | `configure`            | 控制平面，元件暫停時 | `FlowEngine` 保證不與處理並行  |

### 解碼策略

- **VideoToolbox 的 AV1**：`FlowVideoToolbox` 以 `kCMVideoCodecType_AV1` 硬解（M4 Max 的 `VTIsHardwareDecodeSupported` 為 true），上線後 `FlowDav1d`（見[解碼策略](../docs/architecture/engine.md#解碼策略)）成為其 fallback。av1C 同 avcC／hvcC 經 `SampleDescriptionExtensionAtoms` 傳入；原生輸出排列與 10-bit 的轉換成本待量測（比照 HEVC、VP9）；AV1 依解碼順序輸出、隱藏幀由 show_existing_frame 顯示，`FrameReorder` 每幀自成 epoch、reorder depth 為 0；FormatMatrix 的 AV1 項目改為 `hardware` 期望。
- 軟解可用的排列隨[幀排列](#內建步驟)擴充：12-bit、RGB 與低位對齊的單色上線後，VP9、HEVC 與 AV1 的 12-bit、RGB 編碼與 HEVC、AV1 的 10-bit 單色也可軟解。

### 時鐘與 A/V 同步

現況見[時鐘與 A/V 同步](../docs/architecture/engine.md#時鐘與-av-同步)。

**同步模式**

- **刷新率**：全螢幕時可請求切換刷新率。刷新率只由輸出幀率決定；依刷新率決定輸出的節點只讀顯示器能力（見[時間](#時間)），避免兩者互相追逐。

**起播對齊**：`display-resample` 鎖定時 A/V 偏差可達半個 callback 間隔（24 Hz callback 約 ±20.8 ms），由時鐘以至多 0.05% 的微調約 40 秒收斂。改為起播（seek、恢復播放）時依刷新格線裁掉或補上至多半幀的音訊，讓幀的邊界落在 callback 上，鎖定時偏差即約為 0。

**落後時降級**（依序、含遲滯，每一步記錄於統計 OSD）

- **沒有 Frame Graph**：降低節點品質層級（見 [Governor](#governor)）→ 解碼器略過非參考幀（`VideoDecoder.skip`，依 Render 執行緒發布的 `videoLag`，見[選幀](../docs/architecture/engine.md#時鐘與-av-同步)）→ 顯示端丟幀。
- **有 Frame Graph**：降低節點品質層級 → bypass 最慢的段 → 顯示端丟幀。

> 段可能讀前後幀（如 VS 腳本），丟輸入幀會讓結果出錯，故有 Frame Graph 時不在它之前丟幀、也不略過非參考幀。

**起播、Seek、暫停、倍速**

- 暫停時字幕／OSD 變更也繪製單幀。
- **倍速的時鐘過渡**：控制平面改速率時時鐘立即換速，但已送出的音訊仍以舊速率播出：輸出延遲、到下一次 IO callback 的等待，加上 time-stretch 內已處理的約 2048 frames（見[倍速](../docs/architecture/audio.md#倍速)）。音畫差為 `|新速率 − 舊速率|` 乘以三者之和，低於 `hardResyncThreshold`（50 ms）時以至多 0.5% 修正、持續數秒，超過時一次跳過整個誤差（藍牙達數百 ms、多幀）；由程式推得、未實測。有音訊驅動時，改由 `AudioTimestamp` 回報該次 pull 的幀以何速率被聽到，時鐘在新速率被聽到的 host time 換速。屆時 `setRate` 不再重新錨定，但播放中仍須寫入時鐘（如寫回同一錨點）遞增版本，否則讀到舊速率的起播又會以舊速率寫入。音訊起播同理：時鐘錨定在首個樣本被聽到的未來時間、往回外推，其間暫停會停在起點前；改為停在起點、到該 host time 才起步。
- `audio.delay` 只修改音訊時間映射；字幕依每次繪製的顯示媒體時間（選幀用的同一個時間）選取，丟幀時不失步。

### 狀態機與 Seek

- **Demux 快取**：核心在 `PacketSource` 提供前向快取（依秒數 + 位元組上限）與後向快取，讓短距離倒退無需重新讀取網路。

### Presenter

現況見 [`docs/architecture/engine.md`](../docs/architecture/engine.md#presenter)、[輸出色彩](../docs/architecture/rendering.md#輸出色彩)。

- **`preferredDynamicRange`**：實測 macOS 26 取代 `CALayer.wantsExtendedDynamicRangeContent` 的 `preferredDynamicRange` 是否適用（現況見[輸出色彩](../docs/architecture/rendering.md#輸出色彩)）。
- **compositor 的峰值**：依[輸出色彩](../docs/architecture/rendering.md#輸出色彩)的 compositor 對應，MaxCLL 遠低於 mastering 峰值的影片（如 4000 nits 母帶、MaxCLL 1000）整體被多壓暗。待決定：drawable metadata 的 mastering 峰值是否改為 `sourcePeak`（MaxCLL 優先）與色彩調整後的峰值；調亮時 compositor 會跟著壓暗而抵銷部分調整，需實機比較。
- **不採用 `AVSampleBufferDisplayLayer`**（PiP 一併捨棄）：Display Graph 輸出 Y'CbCr 交給它時，`WindowServer` 不用 GPU 合成（M4 Max、1280×720 pt：1080p24 的 `WindowServer` GPU 1.75% → 0.05%，4K HDR10 60p 4.53% → 0.06%），工作也沒有轉到其他硬體：解碼兩者相同，scaler（MSR）只在 HDR 時使用且兩者相同。但省下的只是每幀固定的合成成本，不隨 Graph 變重而增加；而複雜情境不成立：沒有 10-bit 以上與帶 alpha 的直接疊合格式，R'G'B' 須轉 Y'CbCr（`x444` 約等於 9-bit R'G'B'），overlay 須在轉換前合成，毛玻璃控制項與 FlowMac 的 SwiftUI 視窗（`AppKitWindowHostingView` 為 content）都使它回到 GPU 合成，且沒有逐幀上屏時間供 pacing 與延遲統計。故維持 `MetalLayerPresenter`。量測方法見[合成](../docs/benchmark.md#合成)。

---

## 渲染

現況見 [`docs/architecture/rendering.md`](../docs/architecture/rendering.md)。

### 雙圖模型

影像處理依時間域分成兩張圖：

```mermaid
flowchart LR
    Dec[Decoder] -->|FrameSink| FG[Frame Graph<br/>使用者排序／預先處理]
    FG --> Q[FrameQueue]
    Q --> DG[Display Graph<br/>每 vsync／固定 hook]
    DG --> P[Presenter]
```

|      | Frame Graph                                                        | Display Graph                    |
| ---- | ------------------------------------------------------------------ | -------------------------------- |
| 驅動 | 依 PTS 順序 pull，領先播放位置執行                                 | 每 vsync 一次，不得阻塞          |
| 節點 | runtime 為 `FrameRuntime` 的節點，可混用多個 runtime               | 僅 `ShaderNode`，且 runtime 為使用中的 `DisplayRuntime` |
| 順序 | 使用者任意排序                                                     | 依 hook 固定                     |
| 能力 | 時間窗內前後幀、可改幀率／幀數、延遲不固定                         | 一進一出，可讀已顯示的歷史幀     |
| 限制 | 不得依賴顯示參數（視窗尺寸、EDR headroom、OSD）；需要時由節點訂閱唯讀 Property 自行重設 | 不得依賴未來幀                   |

> 依賴顯示參數的步驟（縮放到輸出尺寸、tone mapping、字幕／OSD、dither）固定在 Display Graph，其餘處理放 Frame Graph。

### Frame Graph

現況（接上設定、加入與移除節點、根佇列、stage、generation 與 `reset`、落點、時間驗證、預算、bypass 與期限、沒有節點時、統計）見 [Frame Graph](../docs/architecture/rendering.md#frame-graph)。

- **參數變更**：目前參數改變即以新的實例重建段；類型與位置不變時改為沿用實例、交給它新參數（見[節點類型與參數](#節點類型與參數)），段能就地套用時不重建。
- **格式**：段間一律傳 IOSurface-backed `VideoFrame`；預設維持原生 YUV（4K `rgba16Float` 一幀約 66 MB，不利預讀），節點可宣告需要線性 RGB，由下游 runtime 轉換。
- **格式協商**：顯示 runtime 改變時解碼器仍依第一段協商、`heldFrames` 取較大者，但最後一段的輸出仍依載入時的顯示 runtime 檢查，改為重新建立。bypass 後的第一段不接受解碼器的排列時，目前略過該段，改為換用解碼器。
- **預算**：段數或 `heldInputFrames` 增加使 `decoderHeldFrames` 變大時目前換用解碼器（VideoToolbox 自管 pool、不使用 `heldFrames`），改為只在有固定 pool 的解碼器時換用。
- **幀率改變**：最後一段的 `frameRate` 播放中改變時 `FrameRateRange` 跟著更新，`RenderLoop` 的停頓間隔與名目幀長仍為載入時的值，改為一併更新。
- **顯示資訊**：框架不因顯示參數變化重新編譯 Frame Graph；節點若要依顯示參數決定輸出，自行訂閱唯讀 Property 並更新設定，走一般重新編譯流程。補幀等依刷新率決定輸出幀率的節點見[時間](#時間)。
- **即時性**：前以根佇列、後以 `FrameQueue` 隔離；預讀深度目前同 `FrameQueue` 的高水位。改以預讀深度（預設約 0.5 s，並受記憶體上限約束）吸收延遲抖動；高輸出幀率下記憶體上限使預讀低於約 0.2 s 時，改觸發落後降級而非繼續縮短。根佇列的高水位暫同 `FrameQueue`。
- **GPU 爭用**：GPU 段與 display pass 共用 GPU，單一 command buffer 過長會延遲 display pass 而掉幀；GPU 段依計時限制每個 command buffer 的工作量，上限實測後決定。

### 時間

- **邊界**：keyframe seek 的起點與 EOF 處前後幀不足時，由 runtime 以邊界幀補齊。
- **依刷新率的輸出幀率**：補幀（AI-04）時再設計：節點從 `FlowEngine` 提供的 `最高刷新率 ÷ (k × rate)`（k 為正整數）候選中選輸出幀率，確保 `display-resample` 成立，也避免與刷新率互相追逐。
- **旋轉**：`TextureTransform` 另加 mpv `NAME_rot`，供在 `scale` 之前旋轉的 Display 節點。

### 節點類型與參數

現況（`NodeType`、`NodeParameter`、清單、正規化、編譯與檔案參數）見[節點類型與參數](../docs/architecture/rendering.md#節點類型與參數)。

- **位置**：實例的 `descriptor.placement` 決定放 Frame 或 Display。使用者 shader 不是節點類型：`FlowUserShaders` 依 `render.user-shaders` 註冊 `.display(hook)` 的節點（見 [UserShaders](../docs/architecture/modules.md#usershaders)）。
- **參數變更**：類型與位置不變時沿用實例、交給它新參數；Display 節點 `configure` 結果不變時不重建 plan（PIPE-04），需要重編 pipeline state 時由節點的準備處理；Frame 節點見 [Frame Graph](#frame-graph) 的參數變更。不另設「即時」旗標。
- **覆寫匯入的檔案**：覆寫使用中的同名檔案時是否重建，待 VapourSynth 節點決定。

### 節點編輯

現況（以清單編輯，[ADR 27](../docs/architecture.md#架構決策)）見[設定視窗](../docs/settings.md#設定視窗)。

- **之後**：控制面板的 bypass 開關、流程的圖形化、組合存成預設（同 mpv profile）；契約支援多輸入節點（比較、分割畫面、遮罩）時再評估圖形編輯，清單為其退化檢視。

### Display Graph

對應 [`docs/architecture/rendering.md`](../docs/architecture/rendering.md#display-graph) 的 Display Graph 各小節。

#### Runtime 介面

節點（做什麼）、runtime（怎麼執行）、語言前端（怎麼寫）三者分離（[ADR 10](../docs/architecture.md#架構決策)）；Frame Graph 與 Display Graph 的契約見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)。

- **逐像素節點**：輸出像素只取決於輸入的同一像素、且不改尺寸的節點（YUV→RGB、線性化、tone mapping 等）於 descriptor 標示逐像素，可與相鄰步驟合併成同一個 pass；需讀鄰近像素或改變尺寸者為取樣節點。
- **能力即規則**：`DisplayRuntime` 改為依已排序的 hook 計畫建立 pipeline，內建步驟與 fallback 由它提供。runtime 依需要組合 `FrameRuntime`／`DisplayRuntime`（如 Metal 4 runtime 兩者皆實作、`VSRuntime` 只實作前者）。
- **擴充方式**：
  - 節點：實作某 runtime 的節點協定（如 `FlowEffects` 的縮放器實作 `Metal4SamplerNode`）。
  - Shader 語言：前端模組，編譯為 runtime 可執行的形式，節點實作該 runtime 協定（如 `FlowGLSL` → MSL → `FlowUserShaders` 的 `UserShaderNode: Metal4ShaderNode`，見 [UserShaders](../docs/architecture/modules.md#usershaders)）。
  - 執行環境：runtime 模組，實作 `FrameRuntime`／`DisplayRuntime` 與自己的節點協定（如 `FlowVapourSynth`、`FlowCoreML`）。

> 連續同 runtime 的節點不論來源語言都合併進同一段（同一個 command buffer、共用 heap aliasing 與 GPU 計時）；跨 runtime 邊界才有轉換成本。

**職責分工**（現況之外）：

|      | `FlowGraph`（核心）                                        | `NodeRuntime`（模組）                           |
| ---- | ---------------------------------------------------------- | ----------------------------------------------- |
| 資源 | 預讀深度與記憶體上限                                       | heap aliasing、buffer pool                      |
| 轉換 | 決定哪裡需要色彩空間或格式轉換                             | 提供轉換實作                                    |

#### 內建步驟

- **可取代**：內建步驟改為節點形式的必填插槽，預設節點由 `DisplayRuntime` 提供；模組可取代（如 `FlowDolbyVision` 於有 RPU 時取代 YUV→RGB 做 reshaping）。
- **`render.tonemap` 的 `auto`**：有動態 metadata（HDR10+、DV）且有對應模組時改用模組（現況見[內建步驟](../docs/architecture/rendering.md#內建步驟)）。
- **降級**：`tonemap` 節點執行中逾時時 fallback 到 `bt2390`；Governor 只在同一條路徑內降級（如動態改靜態），不在播放中切換 compositor／Graph。
- **幾何**：另套用 Property `video.aspect`，並依 `VideoFrame.geometry` 逐幀套用；Frame Graph 與 `scale` 之前的 hook 皆處理未旋轉的儲存畫面。
- **Matrix**：完整支援 BT.2020 CL、SMPTE 240M、YCgCo、ICtCp、identity（RGB）等，不再近似。
- **線性光約定**：顯示線性（套用來源 EOTF），1.0 = SDR 參考白（203 nits，BT.2408），與 EDR 一致；兩張圖與所有模組共用。
- **亮度基準**：`CAEDRMetadata` 以 1.0 = 100 nits 為準，Graph tone mapping 以 1.0 = 203 nits（BT.2408）輸出；以實機 A/B（同一 PQ 灰階分別經兩條路徑，ScreenCaptureKit HDR 擷取比較）校準兩條路徑的亮度，必要時調整其中一方。

**幀排列**：`VideoPixelFormat` 擴充到所有平面配置，以既有的屬性描述（見[內建步驟](../docs/architecture/rendering.md#內建步驟)），屬性的值隨排列增加（如 RGB、alpha）。每種排列有實際的產生者才加入，附 plan golden 與端到端測試。

| 排列 | CoreVideo | 產生者 | 顯示端 |
| --- | --- | --- | --- |
| 單平面 luma（16-bit、低位對齊） | `L016`；低位對齊的 10／12-bit 以自訂型別描述 | 軟解單色（FFmpeg HEVC 4:0:0 的 `gray10le` 等；8／10-bit 目前由 VideoToolbox 解碼） | 同 `gray`、`gray10`（見[內建步驟](../docs/architecture/rendering.md#內建步驟)） |
| 12／16-bit | `sv22`、`sv44`（只有 video range、沒有 4:2:0）；軟解的低位對齊三平面比照 `yuv420p10` 以自訂型別描述 | HEVC RExt 12-bit、ProRes、AV1 Professional | code scale 由位元深度與對齊推得；ProRes 實測為 VideoToolbox 的原生輸出（M4 Max），HEVC RExt 12-bit 待實測 |
| packed | `y416`、`v210`、`2vuy` | VideoToolbox ProRes 4444 with alpha | `y416` 為單張 `rgba16Unorm`；`v210` 需在 shader 解包 |
| RGB | `BGRA`、`b64a`、三平面 GBR | PNG、QTRLE、H.264／VP9 RGB（matrix identity） | 省略 `yuvToRGB` |
| alpha | `v0a8`、`y416`、`s4as` | VideoToolbox HEVC with alpha、ProRes 4444 | 先決定合成背景（黑、棋盤格或透明視窗） |

- **Shader 特化**：新的平面配置加入 `FLOW_FC_PLANES` 的值，對齊只改變 code scale uniform，色彩模型以 function constant 特化，屬 Shader ABI 變更；組合數增加後 `Metal4Context.prewarm` 只預建常見組合，其餘在首次需要時編譯。
- **格式協商**：新排列加入 `acceptedPixelFormats` 後，解碼器才能選用（見[解碼策略](../docs/architecture/engine.md#解碼策略)）。

#### Hook Points

內建步驟之間開放 **Hook Point**，順序對齊 mpv，以相容 mpv 使用者 shader（見 [GLSL 與使用者 Shader](#glsl-與使用者-shader)）：

```mermaid
flowchart LR
    A[FrameQueue] --> P[plane] --> CU([chroma 升取樣]) --> PS[plane-scaled] --> MG([合併]) --> N[native]
    N --> RGB([YUV→RGB]) --> M[main] --> LIN([線性化*]) --> L[linear*] --> SIG([sigmoid 化*]) --> SG[sigmoid*]
    SG --> PK[pre-kernel] --> S[scale] --> PO[post-kernel] --> SD[scaled] --> T[tonemap] --> O[output] --> OV[overlay] --> D[dither]
```

\* 依 `render.scale-light` 啟用。

| Hook            | mpv 對應                              | 色彩空間／格式             | 典型節點                                                    |
| --------------- | ------------------------------------- | --------------------------- | ----------------------------------------------------------- |
| `plane`         | `LUMA`、`CHROMA`、`ALPHA`、`RGB`、`XYZ` | 解碼器原生單一平面          | 亮度預放大（FSRCNNX、RAVU）、chroma 重建（KrigBilateral）   |
| `plane-scaled`  | `CHROMA_SCALED`、`ALPHA_SCALED`       | 單一平面，已縮放到 luma 尺寸 |                                                             |
| `native`        | `NATIVE`                              | 合併平面，4:4:4 原生 YUV    | 去色帶                                                      |
| `main`          | `MAIN`、`MAINPRESUB`                  | 非線性 RGB（來源轉移函數）  | Anime4K                                                     |
| `linear`        | `LINEAR`                              | 顯示線性 RGB，`rgba16Float` |                                                             |
| `sigmoid`       | `SIGMOID`                             | sigmoid 化的顯示線性 RGB    |                                                             |
| `pre-kernel`    | `PREKERNEL`                           | 依 `render.scale-light`     |                                                             |
| `scale`         | 縮放器                                | 依 `render.scale-light`     | FSR 等（現有縮放器見 [Effects](../docs/architecture/modules.md#effects)） |
| `post-kernel`   | `POSTKERNEL`                          | 輸出解析度，依 `render.scale-light` | SSimSuperRes                                       |
| `scaled`        | `SCALED`                              | 輸出解析度，sigmoid 已還原  | 銳化、Film grain\*\*                                        |
| `tonemap`       | —                                     | 顯示線性，依 EDR headroom   | BT.2390、Hable、動態 tone mapping                           |
| `output`        | `OUTPUT`                              | 顯示參照，目標轉移函數編碼  |                                                             |
| `overlay`       | —                                     | 同 `output`                 | 字幕、OSD（`OverlayFrame` 由 runtime 合成）                 |
| `dither`        | —                                     | 目標 drawable 格式          | Dither                                                      |

\*\* AV1 的 film grain 目前由 dav1d 在 CPU 套用（見[解碼策略](../docs/architecture/engine.md#解碼策略)）；改由此節點套用時 `VideoFrame` 須帶 grain 參數，並取代 dav1d 的 CPU 套用。

現況（各 hook 的排序、單選、綁定、平面、規格與縮放光域）見 [Hook Points](../docs/architecture/rendering.md#hook-points)，紋理命名空間（`BIND`、`SAVE`）見[紋理表](../docs/architecture/rendering.md#紋理表)，以下為其餘：

- **RGB 來源**：`VideoPixelFormat` 加入 RGB 排列時，`plane` 只有 `RGB` 觸發（同 mpv）；`plane`、`plane-scaled`、`native` 須 runtime 能從紋理讀 Y'CbCr 才綁定。
- **縮放器分方向**：`render.scale` 同時用於升頻與降頻；mpv 另有 `dscale`（預設 hermite，降頻不振鈴），需要時加 `render.dscale`。
- **座標**：另加 mpv `NAME_rot`。
- **色彩轉換**：節點在 descriptor 宣告的色彩空間與 hook 不同時，`FlowGraph` 決定插入位置，轉換節點由 runtime 提供（現在略過該節點）。

#### 編譯

- **監控**：Display 節點的逾時 bypass 見[編譯](../docs/architecture/rendering.md#編譯)；彙整的耗時另供 Governor 使用。

#### DisplayRuntime

1. **資源**：Frame Graph 段輸出要進 `FrameQueue`，由 `CVPixelBufferPool` 配置（Display Graph 的暫存紋理見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)）。
2. **合併 pass**：依 `DisplayPlan` 把同一 pass 的步驟編成單一 kernel；Frame Graph 的 Metal 段同此規則。
   - 只含內建步驟：uber kernel 另以 function constant 開關各步驟（線性化、tone mapping、dither 等）。
   - 含 `Metal4PointwiseNode`：比照 sampler（見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)），以 static linking 與 `specializedName` 連入 `flow_display`，每個 hook 一個呼叫點（`flow_<hook>`，以 function constant 開關），不切 pass；同一 hook 的第二個節點，或 kernel 的固定步驟順序容不下時（如 gamma 光域 tone mapping 的 `linearize` 在 `scaled` 之後），才切開。組合多時背景編譯，就緒前比照「Pipeline cache」先執行未合併的 plan。
3. **只用 compute**：render 專屬功能的替代：
   - mpv fragment 型 hook 編成 kernel；`dFdx` 等微分以 quad shuffle 模擬，隱含 LOD 取樣改為 `level(0)`。
   - 字幕不畫四邊形，改取樣 overlay 紋理（見[字幕](#字幕)）。
   - 不用 MetalFX，縮放器以 kernel 實作（encoder 種類為 macOS 27 實測）：
     - 空間升頻（`MTLFXSpatialScaler`）：內部用 render pass，且無法併入 pass。
     - 時序升頻（`MTLFXTemporalScaler`）、時序降噪升頻（`MTLFXTemporalDenoisedScaler`）：只用 compute（Metal 4 版時序升頻另用 machine learning encoder），但需要渲染器產生的深度與運動向量，影片沒有；時序升頻以光流補足見[待決策](#metalfx-時序升頻是否作為-frame-graph-節點)。
     - 幀生成（`MTLFXFrameInterpolator`）：同樣需要深度與運動向量，且內部混用 render 與 compute。
4. **Pipeline cache**：內建步驟的背景預建見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)；另以 `MTL4Archive` 跨啟動持久化；首幀不等待選配節點：pipeline 未就緒時先 bypass，就緒後再啟用。
5. **計時**：各 pass 的抽樣計時見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)；Governor 上線時依其結果決策，合併的步驟共用一個量測值。

### Governor

依處理預算自動切換節點品質層級，讓昂貴節點（神經網路超解析、高階縮放器）負載過高時先降品質而非直接 bypass。由 `FlowEngine` 決策，`FlowGraph` 經 runtime 套用。

- **品質層級**：節點於 `NodeDescriptor` 宣告層級數（如 AI 模型大小、縮放器 kernel），未宣告者只有一級。各層級輸出的 `NodeSpec` 須相同，故切換不重新編譯、不遞增 generation、保留已預讀的幀。
- **預算**：
  - GPU：兩張圖所有 pass 的 GPU 時間佔經過時間的比例 ≤ Property `render.gpu-budget`（預設 0.8），依 runtime 的 GPU 計時。
  - Frame Graph：預讀水位持續下降視同超出預算，涵蓋 CPU、ANE 等非 GPU runtime。
  - `ProcessInfo.thermalState` 達 `.serious` 或啟用低耗電模式時調降預算。
- **決策**：超出預算時，將近期耗時最高且仍可降的節點降一級；持續低於預算一段時間才逐級回升，回升後立即超出則暫時鎖定該層級，避免來回切換。
- **與降級的關係**：為落後降級的第一步；所有節點降至最低層級仍不足才進入後續步驟。
- **控制**：Property `render.governor`（`auto`／`off`）；各節點的層級顯示於統計 OSD。

---

## 模組

現況見 [`docs/architecture/modules.md`](../docs/architecture/modules.md)。

### 模組模型

- 實作另含功能模組。

#### 外部模組

現況（`ExternalModule`、加入、`retire`、安全模式、分工、ABI 的入口、能力與結構、來源、載入、載入中崩潰的復原）見[外部模組](../docs/architecture/modules.md#外部模組)。第三方模組以 C ABI 在行程內載入，不限語言；不用 ExtensionKit、XPC 與 wasm，內建模組維持靜態連結，library validation 已停用（ADR 28）。

- **分工**：`FlowExternal` 另含安裝。

##### ABI

- **版本**：凍結 ABI 1 起保留 N 與 N−1 的 adapter；新增的欄位與函式各屬一個 capability，讀取端先看 capability、再以 `size` 檢查，不比較 minor 版號。
- **ObjC 型別**（`id<MTLDevice>`、`NSView *`）：在 `__OBJC__` 下為 `__unsafe_unretained id<…>`，否則為 `void *`。
- **資料表示**：資料平面（`Packet`、`VideoFrame`、PCM、overlay、vsync、`DisplayTarget`、`DisplayCounters`）與媒體描述（`VideoFormat`、`AudioFormat`、`Track`、`ColorInfo`）為 struct，不配置。控制平面為 UTF-8 JSON：Property／Command 的值（同 `settings.json` 與 MCP 的 `PropertyValue` 編碼）、vocabulary 的描述、`NodeType` 的參數、`NodeDescriptor`、`NodeContext`、`DisplayPlan`、`player` 的 get、set、observe 與 event。JSON 只增加 key，讀取端忽略不認得的 key，語意的變更以 capability 區分。`FlowExternal` 以 `JSONSerialization` 手寫對應，`FlowModuleAPI` 不加 `Codable`（size）。
- **執行緒**：`async` 方法（`preparePipeline`、`FrameSource.next`）改為 completion，恰好呼叫一次、可在任何執行緒，adapter 以 continuation 接回。
- **涵蓋**：其餘元件：字幕 renderer、audio output、presenter、display、image 與 frame runtime、節點與 `NodeType`；另有 vocabulary、`player`、UI（`NSView *` 交給 `register(_:name:title:nsView:)`）與計數器。presenter 與 display、frame runtime 先以 `x-` capability 提供。
- **Metal 4 節點**：`flow_module.h` 定義 `metal4` 的節點介面（`prepare(device)`、`encode(id<MTL4ComputeCommandEncoder>, const FlowMetal4NodePass *)`、residency set、sampler 函式）；SDK 附 Shader ABI 的標頭（`FLOW_SHADER_ABI_MAJOR` 另行版控，見 [Metal](../docs/architecture/modules.md#metal)）。

##### Display

- **配對**：`metal4` 只接受 `FlowMetal` 的 presenter（`MetalPresenter` 為 internal）；外部 runtime 只接受經 C ABI 註冊的 presenter（`accepts` 收到其 handle 與 id，內建者 handle 為 `NULL`），通常為同一模組。外部 presenter 接內建 runtime 須 `FlowMetal` 開放 `MetalPresenter`，有需求時以 `presenter.metal4-destination` 加入。
- **Plan**：host 為每個 `DisplayPlan` 編號，只編碼一次 JSON（`FlowPlan`：`id`、`json`）；`makePipeline`、`isPipelinePrepared`、`preparePipeline`、`ImageRenderer.render`、`Presenter.apply` 傳 `FlowPlan`，`passTimes(for:)` 只傳 `id`。runtime 以 `id` 為快取的鍵。
- **內建步驟**：外部 runtime 以 `display.step.*` capability 宣告實作的內建步驟，adapter 轉為 `DisplayRuntime.supportedSteps`（見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)），故不必隨 Flow 新增的步驟升 ABI major。
- **節點**：`configure` 共通（`NodeSpec` 為 struct，`NodeContext` 為 JSON）；每幀的介面依 runtime 而異，節點以 `runtime_interface` 帶不透明的 vtable，host 原樣交給同 id 的 runtime。外部 runtime 只收到經 C ABI 註冊、runtime id 相符的節點。
- **每幀**：`DisplayPipeline.render`、`PresenterClient.vsync`／`frameDidPresent` 與 `statistics` 皆為 struct，Render 執行緒上不配置；presenter 在 host 建立的 Render 執行緒以 `CFRunLoopGetCurrent()` 掛 display link。
- **Frame runtime**：`FrameSource` 雙向皆為 completion 的 vtable（`input` 由 host 提供）；每幀一次 continuation 的配置以 Micro 量測。

##### 載入

- **來源**：`--module` 的模組在 `modules.list` 的 `source` 為 `development`（見[安裝](#安裝)的 `modules.list`）。
- **升級**：未載入過的模組升級不需重新啟動。
- **延遲載入**：manifest 以 `provides`（codec、scheme、runtime id）宣告元件；`scripts/bench.sh launch` 超出預算時改為先註冊代理 factory，第一次被選中才載入。
- **限制**：host 不加 `allow-jit`。自帶的 dylib 以 `@loader_path` 與不重複的 install name 連結：dyld 依 install name 重用已載入的 image（如 Flow 的 FFmpeg）。

##### 安裝

- **格式**：`.flowmodule` 為單一 zip 檔，UTType `dev.lanstar.flow.module`（conform `public.data`、`public.archive`，不 conform zip，以免被封存工具開啟）。內容為 bundle：`Contents/flowmodule.json`（必要的 `id`、`name`、`version`（SemVer）、`abi`；選用的 `requires`、`provides`（`codecs`、`schemes`、`runtimes`）、`placement`（`"first"`、`"last"`、`{"before": id}`、`{"after": id}`，預設 `"last"`）、`license`（SPDX）、`repository`（https）；不認得的 key 忽略）、`Contents/MacOS/<binary>.dylib`（arm64，該目錄唯一的 dylib）、`Contents/Frameworks/`（自帶的 dylib，只以 `@loader_path/…` 連結）、`Contents/Resources/`（metallib、String Catalog、授權）。`LocalizedStringResource` 以該 bundle 解析。
- **入口**：只經前端：設定視窗「模組」頁面（開檔、拖放、GitHub URL、Community Modules）與開啟 `.flowmodule`；不是 Command 或 Property，MCP、CLI 與 `flow://` 無法安裝。`FlowSettingsAPI` 定義 `ModuleInstaller`（安裝、解除安裝、清單、檢查更新），由 `FlowExternal` 實作，經 `FlowPlayer` 交給 App。
- **流程**：
    1. 解到 `Installed Modules/.staging/<uuid>/`（`ditto -x -k`），拒絕絕對路徑、`..`、位於 symlink 項目之下的項目與指向外部或不存在的 symlink。
    2. 以 `FlowModuleFormat` 驗證：manifest、id（反向 DNS、單一路徑段、非 `dev.lanstar.flow.` 前綴）、arm64 Mach-O 與 minos、ABI major 與 binary 匯出的 `flow_module_v<abi>`、`requires` 皆為 host 的 capability、ad-hoc 簽章完整（`SecStaticCodeCheckValidity`，不檢查身分）、依賴 dylib 的 install name（`/usr/lib/`、`/System/` 以外的皆為 `@loader_path/…` 指到 `Contents/Frameworks/`，各 dylib 的 install name 不重複）。
    3. 確認：來源、版本、capability、`placement`，並說明模組未簽章、以 Flow 的權限（含 TCC）執行。
    4. 同意後移除 `com.apple.quarantine`（否則 Gatekeeper 可能在 `dlopen` 時拒絕未公證的程式碼），rename 到 `Installed Modules/<id>/<version>/`，寫入 `receipt.json`（`active` 版本、`source`：`file`／`github:<owner>/<repo>`／`catalog`、`sha256`、加入時間 `added`；讀取見[外部模組](../docs/architecture/modules.md#外部模組)的來源）。
    5. 未載入過的 id 以 `FlowPlayer.add` 加入；已載入的以 `retire` 停用舊版並標 `needsRestart`，舊版目錄在下次啟動時刪除。
- **GitHub URL**：接受 `https://github.com/<owner>/<repo>`（latest release）、release 的 tag 頁與附件網址，取副檔名為 `.flowmodule` 的附件。首次安裝即信任該來源，之後依 receipt 的 repo 檢查更新；來源不同的升級須再確認。
- **解除安裝**：`retire` 並刪除 `Installed Modules/<id>/<version>/`，receipt 只留來源。
- **`modules.list`**：`PlayerModule` 另有 `version` 與 `source`。
- **偏好順序**：只來自 manifest 的 `placement`（預設 `.last`），使用者不能調整，不提供 `modules.order`；外部模組之間依加入時間。`placement` 不為 `.last` 者在確認與「模組」頁面標示。
- **資料**：停用與解除安裝都不刪除 `Modules/<id>/`（`ModuleContext.storage`），重新安裝沿用；「模組」頁面可在 Finder 中顯示。id 留有資料而來源與 receipt 記錄的不同時，確認時提醒將讀取先前模組的資料。

##### Community Modules

- **清單**：`community/modules.json`，以 PR 審查；每筆釘住 `version`、附件 URL 與 sha256，並列 `id`、`name`、說明、`repository`、`license`、`abi`。官網建置時發布為 `https://flow.lanstar.dev/modules.json`，並產生列表頁。
- **檢查**：`bun test` 檢查 schema；macOS 的 CI 下載每個附件，比對 sha256 並以 `flow-module catalog lint` 驗證。
- **App**：「模組」頁面讀取清單（ETag；失敗時用 `~/Library/Caches/dev.lanstar.flow/` 的快取）；從清單安裝的模組只依清單更新。

##### 復原

- **載入中崩潰的提示**：因 `.loading` 而停用的模組，下次啟動時提示使用者；目前只記 log。
- **播放中崩潰**：下次啟動讀 MetricKit 的 `MXCrashDiagnostic`，崩潰執行緒上層的 frame 在 `Installed Modules/` 的 image 中時，提示停用該模組。
- **連續崩潰**：啟動後短時間內連續崩潰兩次時，提示以安全模式啟動。

##### SDK 與工具

現況（`FlowModuleSDK`、`FlowModuleSDKTesting`、版本與同步、測試模組、`flow-module` 與其發行）見 [SDK](../docs/architecture/modules.md#sdk)，作者的使用說明見[模組開發](../docs/module-sdk.md)。

- **`flow-module`**：另有 `catalog lint`（見 [Community Modules](#community-modules)）；`install` 只交給 Flow 開啟，同樣經確認。安裝實作後，`.flowmodule` 的解開與檢查（`ModuleArchive`）移到 `FlowModuleFormat`，與 Flow 共用。

### Module API

```swift
protocol ComponentRegistry {                    // 另加 register(_:) overload
    // 外部字幕來源；NodeType 的 overload 已在契約（見節點類型與參數），FrameRuntime 沿用 NodeRuntime 的 overload
}
```

- **UI**：`ui` 現況見 [Module UI](../docs/architecture/modules.md#module-ui)。C ABI 的 `NSView *`（ABI 只用 Apple 保證穩定的 ObjC 型別）由 adapter 交給 `register(_:name:title:nsView:)`。
- **故障**：GPU 或 Frame Graph 段逾時時，立即 bypass 該節點或段並通知使用者，播放不中斷。

### 模組一覽

#### FFmpeg

- 另註冊 `FFmpegBitmapSubtitleRendererFactory`；`FFmpegSubtitleDecoderFactory` 另解碼點陣字幕（SUB-07）。

#### VideoToolbox

- **原生排列**：新編碼先不帶 `kCVPixelBufferPixelFormatTypeKey` 建 session，實測 VideoToolbox 的原生輸出，再只要求該排列；已知結果見[解碼策略](../docs/architecture/engine.md#解碼策略)。
- **HEVC RExt**：12-bit 待[幀排列](#內建步驟)支援後再開放，之前回 `.none`（M4 Max 沒有 12-bit 硬解，要求硬解時建立 session 即失敗）。
- **ProRes**：現況見[解碼策略](../docs/architecture/engine.md#解碼策略)；16-bit 排列（`sv22`／`sv44`）與 alpha（`y416`）上線後改要求原生輸出，4444 保留 12-bit 與 alpha。

#### Metal

- **Runtime**：Frame Graph 上線時 `Metal4DisplayRuntime` 一併實作 `FrameRuntime`。
- **節點協定**：逐像素節點改實作 `Metal4PointwiseNode: ShaderNode`（同 `Metal4SamplerNode` 提供函式，不自行 dispatch），以便不切 pass。
- **內建節點**：色彩轉換與 chroma 升取樣改為節點形式；另加線性化、fallback 縮放器／tone mapping／dither、overlay 合成。

#### GLSL 與使用者 Shader

現況（匯入、`render.user-shaders`、`render.user-shader-opts`、兩種語言的編譯、快取、節點化與求值）見 [UserShaders](../docs/architecture/modules.md#usershaders)；`FlowGLSL` 只做語言前端（見 [GLSL](../docs/architecture/modules.md#glsl)），新增語言（如 Slang）只需新增對應的前端模組。以下為其餘：

- **`//!BUFFER` 與 storage 紋理**：uniform／storage block、`//!STORAGE` 的 `//!TEXTURE`，與 `.metal` 的 `//!TEXTURE`；上線前使用者略過該 shader。
- **相容性**：`input_size`、`NATIVE_CROPPED` 等在裁切上線後帶入裁切。固定的 `//!OFFSET` 由 `scale` 依輸出的 offset 補償；libplacebo 在 1:1 時不重取樣 luma、改移其他平面（實測），差異待查。運算式為了尺寸綁定未 `//!BIND` 的 `NATIVE` 等會多出合併的 pass，若成本可觀改由 `NodeContext` 帶各紋理的尺寸（契約變更）。
- **`.metal`**：放進產生的 struct 故不能宣告 threadgroup 記憶體與 program scope 常數；需要時改為由 kernel 傳入。
- **Pipeline**：首幀不等待：以 `Metal4DisplayRuntime` 的 pipeline cache 背景編譯。
- **與 mpv 的差異**：只掛在 Display Graph；`MAINPRESUB` 等同 `MAIN`（字幕於 `overlay` 合成）；`OUTPUT` 在 `overlay` 之前，不作用於字幕與 OSD（同 vo_gpu；libplacebo 在之後）。
- **參考實作**：除上列差異外，語意以 libplacebo 的 mpv shader 解析為準（只比對行為，不移植程式碼）。解析較嚴格處：區塊只在行首的 `//!` 結束、名稱須為 GLSL 識別字、`//!COMPONENTS` 為 1～4、`//!SIZE` 每維至多 65536、名稱重複即報錯；較寬鬆處：RPN 接受負數常數、`.metal` 的 `//!FLOW` 與第一個區塊之間可有其他文字（忽略）。未檢查、留給 runtime：`//!BUFFER` 資料長度與 std140／std430 配置是否相符、紋理尺寸的 GPU 上限。`float` 參數未給 `//!MINIMUM`／`//!MAXIMUM` 時範圍為 `Float` 的有限極值，參數值一律先正規化（夾在範圍內、整數型別取整）再用於前置定義與運算式。

#### VapourSynth

現況見 [VapourSynth](../docs/architecture/modules.md#vapoursynth)（找 VS 與 Python、載入、`VSRuntime`、幀編號、重定時、輸出排列、節點類型 `vapoursynth.script`、腳本匯入與設定頁面）。

- **Seek 成本**：QTGMC 等重腳本的求值時間未量（本機沒有 plugin）；簡單腳本的量測與不沿用 VS 圖的理由見[成本](../docs/architecture/modules.md#vapoursynth)。若重腳本的求值超出 seek 的預算，改沿用 VS 圖（序號跨 generation 延續，來源 filter 在 generation 起點補邊界幀），前提是能確認舊 generation 的快取幀不會被取用。
- **全域狀態**：未量的項目：VS plugin（ffms2、bestsource 等）連結 Homebrew 的 FFmpeg，與 Flow 隨附的 FFmpeg 同時載入（install name 不同，two-level namespace 下符號不衝突，但多佔一份記憶體，`av_log` 等全域設定各自獨立）；QTGMC 等常見 plugin 的相容性。
- **輸出排列**：RGB 與浮點等[幀排列](#內建步驟)上線後再開放，不再轉換為三平面 Y'CbCr。
- **節點**：選配預設節點（QTGMC 等，宣告參數，以 `VapourSynthScript.arguments` 傳入腳本）。
- **UI**：設定頁面另加腳本編輯、VS plugin 管理。

---

## Player API

現況見 [`docs/architecture/player-api.md`](../docs/architecture/player-api.md)。

### Command／Property 系統

- **Property**：另有 `video.params.colorspace`、`render.governor`、`render.gpu-budget`、`video.aspect`、`audio.delay`、`display.refresh-rate`／`display.max-refresh-rate`（唯讀）；唯讀 `video.params`。
- **Command**：另有 `node.enable`、`screenshot`、`sub.add`。
- 對接：
  - App Intents／捷徑／AppleScript → 包裝常用 Command。

### 平台整合

- **視窗**：多視窗、浮動視窗、Spaces。
- **檔案存取**：播放紀錄（含歡迎視窗的最近播放）改以一般 bookmark 跟著移動、改名的檔案（不啟用 App Sandbox）。
- **歡迎視窗**（UI-08）：即未開啟媒體時的播放視窗，取代 `EmptyPlayerView`，不另開 scene：維持單一視窗與啟動時 attach 一次的 video view，開檔後照常由 `PlayerWindowController.fit(video:)` 調成影片尺寸，關閉即結束 Flow。
    - **顯示時機**：`playback.path` 為 `nil`、`applicationDidFinishLaunching` 之後，且沒有開檔中的請求（`AppModel.open` 起到 `PlayerModel.open` 返回）。AppKit 在 `applicationDidFinishLaunching` 前送出啟動時要開的檔案與 `flow://open` 連結，故從 Finder、`flow` 啟動時不建立、不出現，不在 PERF-02 的路徑上；開檔中只露出 video view 的黑底。`stop` 或開檔失敗使 `playback.path` 回到 `nil` 時再出現，錯誤的 alert 疊在其上；MCP 的 `load` 也使其消失。
    - **內容**：App 圖示與名稱、`Open…`（⌘O）與拖放提示（PLAY-05 後加開啟網址），以及最近播放的列表：檔名、所在資料夾（家目錄縮為 `~`）、上次播放時間；會續播的附進度與續播位置，播完的標示已看完。點兩下或 Return 經 `AppModel.open` 開啟，同 Finder 依播放紀錄續播；出現時選取第一列，Return 即續播最近的檔案。右鍵可在 Finder 中顯示、從最近播放移除，另可清除全部（先確認）。寬度不足時改為單欄。不顯示縮圖：每個檔案都須解碼，QuickLook 也讀不了 MKV 等格式。
    - **資料**：最近播放即[播放紀錄](../docs/settings.md#播放紀錄)依上次播放時間排序的前 20 筆，不另存清單；不用 `NSDocumentController` 的最近文件，否則 MCP 開啟的檔案不在其中，兩份清單不一致。PLAT-13 的 Dock 選單與「打開最近使用」用同一來源。移除即刪除該檔案的紀錄，續播位置與調整一併忘記。
    - **`FlowLibrary`**：`PlaybackHistory.recent(limit:)` 等未寫入的儲存完成後查詢（`LibraryStore` 依 `lastPlayed` 排序並設 `fetchLimit`）；`Library.store` 不存在時回傳空陣列、不建立，store 仍在第一次開檔時建立。查詢在背景開啟 store，之後開檔不再等它建立。`forget(_:)`、`forgetAll()` 先丟棄該路徑未寫入的儲存再刪除。`PlaybackEntry.resumePosition` 公開 `ResumePolicy` 的結果，列表與開檔對是否續播的判斷一致。
    - **`FlowUI`**：`WelcomeView` 只接收值型別 `RecentFile` 的陣列與動作（開啟、開檔面板、移除、清除），不依賴 `FlowLibrary`（前端之間互不依賴，見[依賴方向](../docs/architecture/packages.md#依賴方向)）。`PlayerView` 未開啟媒體時顯示 App 傳入的 placeholder。
    - **`FlowMac`**：`AppModel` 持有開檔中的請求數與 `isLaunched`（`AppDelegate` 在 `applicationDidFinishLaunching` 設定），歡迎視窗每次出現時重新查詢，把 `PlaybackEntry` 轉成 `RecentFile`。檔案是否存在在背景檢查，不存在的列淡化並標示；未檢查完或卡住（如離線的網路磁碟）的列照常顯示。
    - **互動**：歡迎視窗接收點擊（`EmptyPlayerView` 不接收），空白處以 `WindowDragGesture` 移動視窗，拖放照常開檔。須確認未開啟媒體時停用的綁定選單項目（如 ↑ ↓ 調音量）不攔截列表的按鍵；會攔截時，未開啟媒體時不設這些項目的 key equivalent。
    - **驗證**：`FlowLibraryTests` 測排序、上限、移除與未寫入的儲存、store 不存在時不建立；`scripts/bench.sh launch` 的 `firstFrame` 不退步。完成後更新 [`player-api.md`](../docs/architecture/player-api.md#平台整合) 的平台整合、[`settings.md`](../docs/settings.md#播放紀錄) 的續播方式與 [`getting-started.md`](../docs/getting-started.md)。
- **網路來源**：SMB／WebDAV／HTTP 為 `MediaSource`（`FlowNetwork`）；HLS 由 demuxer 處理（見[核心協定](#核心協定)）。SMB 以 `libsmb2` 在行程內實作，讀取可逾時與取消；不掛載（`NetFS` 的核心讀取無法中斷），不用 `libsmbclient`（GPLv3）。
- **自動化**：App Intents、AppleScript、`flow://` 的其他動作（現有 `flow://open`，見 [`cli.md`](../docs/cli.md#url-scheme)），`flow` 讀取 Property 與等待播放結束；MCP tools 另提供網路來源（PLAY-05），`statistics` 隨 `PlayerStatistics` 補上統計 OSD 的其餘欄位（見[可觀測性](#可觀測性)）。
- **外接顯示**：多顯示器同時輸出。

---

## 音訊

現況見 [`docs/architecture/audio.md`](../docs/architecture/audio.md)。

### Passthrough

核心、契約與 FFmpeg 的封裝已實作（見 [Passthrough](../docs/architecture/audio.md#passthrough)），缺可直通的音訊輸出（PLAY-16）：

- **需要另一個 `AudioOutput`**：AVAudioEngine 只輸出可混音的 PCM。macOS 上可行的做法是 Core Audio HAL 的獨佔模式（同 mpv 的 `coreaudio_exclusive`）：以 `kAudioDevicePropertyHogMode` 獨佔裝置、關閉混音（`kAudioDevicePropertySupportsMixing`），把 output stream 的 `kAudioStreamPropertyPhysicalFormat` 設為裝置在 `kAudioStreamPropertyAvailablePhysicalFormats` 列出的 `kAudioFormat60958AC3`，再以 `AudioDeviceIOProc` 寫入 16-bit 的 burst（樣本 × 32768）。`AVSampleBufferAudioRenderer` 收 AC-3／E-AC-3 但由系統解碼，macOS 上是否位元流輸出未經證實，不採用。
- **無法驗證**：須接上能顯示輸入編碼的擴大機或電視，確認位元流逐位元送達；開發機（MacBook Pro 內建喇叭、AirPods）沒有列出 `kAudioFormat60958AC3` 的裝置。Apple Silicon Mac 沒有內建光纖輸出，HDMI 驅動回報的格式（E-AC-3 需 192 kHz、TrueHD 需 8 聲道 192 kHz 的 HBR）也須實機確認。

設計方向（實作前在實機驗證後定案）：

- `FlowCoreAudio` 模組實作 HAL 獨佔的 `AudioOutput`：`supportsPassthrough` 依目前裝置的 physical formats 回報，`make` 只接受 burst 格式（PCM 交給 `FlowAVAudio`）；時間戳與不連續沿用 `FlowModuleAPI` 的 `OutputTimeline`；暫停時停止 IOProc、釋放獨佔並還原裝置格式；裝置不再接受時以 `outputFormatDidChange()` 通知核心換回 PCM。
- 在設定視窗加入 `audio.passthrough` 的開關。
- DTS-HD MA、TrueHD 以外的 HD 格式：spdif muxer 的 `dtshd_rate` 可送完整的 DTS-HD（HBR），目前只送核心。
- 接收端的解碼延遲無法查詢，待有 `audio.delay` 時由使用者補償。

---

## 字幕

現況見 [`docs/architecture/subtitles.md`](../docs/architecture/subtitles.md)。

| 職責     | 實作                        | 範圍                                                                                     |
| -------- | --------------------------- | ---------------------------------------------------------------------------------------- |
| 解碼     | `FlowFFmpeg`（libavcodec）  | 點陣：PGS、VobSub、DVB、XSUB → `bitmap`（文字字幕見[字幕](../docs/architecture/subtitles.md)） |
| 渲染點陣 | `FlowFFmpeg`                | RGBA → IOSurface                                                                         |

- **儲存尺寸**：`FlowLibass` 未設 `ass_set_storage_size`，libass 以方形像素計算；非方形像素的影片與依來源尺寸的特效（`\blur` 等）須在 `OverlayTarget` 加來源的儲存尺寸與像素長寬比後設定。
- **外部字幕檔**：同樣經 `Demuxer`（libavformat）讀取，開檔時一次讀完並解碼。
- **軌道意圖**：runtime 沒有 `overlay`（見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)）或字幕 renderer 的模組停用時，`sub.track` 寫為 `nil`，改配有它的 runtime 或重新啟用模組後不恢復（見[啟用與停用](../docs/architecture/modules.md#啟用與停用)）。改為分開使用者要求的軌（意圖）與實際啟用的軌，能力恢復時自動切回；兩條路徑一起改，於第三方模組的 Display 階段或模組改選需要時做。
- HDR 字幕亮度可設定（Property，預設 203 nits，即 `DisplayStep.Overlay.hdrWhite`，見[內建步驟](../docs/architecture/rendering.md#內建步驟)）。
- 支援雙字幕（兩個 `SubtitleRenderer` 實例；`RenderLoop` 的 `OverlayLayers` 加副字幕、OSD 欄位，`DisplayPipeline.render` 的 overlay 改為同樣固定欄位的值型別，仍不配置）、外部字幕自動比對、模組擴充字幕來源。

---

## 可觀測性與測試

現況見 [`docs/architecture.md`](../docs/architecture.md#可觀測性與測試)。

### 可觀測性

- `FlowSignpost`：每個 pass 的 interval（`FlowSignpost.renderPass` 已定義，未發出）。
- **統計 OSD**（現況見[可觀測性](../docs/architecture.md#可觀測性)）：隨各功能在 `PlayerStatistics` 補上降級層級、Governor 品質層級、A/V 漂移，並列於 OSD 與 MCP `statistics`。

### 測試策略

- **單元測試**：Governor（以模擬耗時驗證遲滯）。
- **Golden image**：每個內建節點以參考畫面比對（容許 ΔE／PSNR 閾值）；常見 mpv shader 與 mpv 輸出比對。
- **一致性測試語料**：涵蓋各容器、編碼、HDR 格式、字幕格式的測試影片集（含邊界案例：VFR、損壞檔、超長 GOP）。
- **幀時間測試**：負載不足時依序降級且不在模式間來回切換（現況見[測試策略](../docs/architecture.md#測試策略)）。
- **Fuzzing**：Demux 與字幕解析以 libFuzzer 針對畸形輸入。

---

## 架構決策

現況見 [`docs/architecture.md`](../docs/architecture.md#架構決策)；編號與之共用。

| #   | 決策                                                  | 替代方案                             | 理由                                                                                            |
| --- | ----------------------------------------------------- | ------------------------------------ | ----------------------------------------------------------------------------------------------- |
| 29  | 第三方模組經 C ABI（`flow_module.h`）在行程內載入，major 加 capability 字串 | Swift library evolution 凍結 `FlowModuleAPI`；ExtensionKit／XPC；wasm | 不限語言；`FlowModuleAPI` 仍可隨時重構，只改 adapter；熱路徑只多一次函式指標呼叫；能力以字串取交集，不比較 minor |
| 30  | C ABI 的控制平面用 JSON，資料平面與媒體描述用 struct | 全部用 C struct 或 tagged union | 控制平面的型別多且常變（`PropertyValue`、`DisplayPlan`），JSON 只增加 key 即可相容，並沿用 `settings.json` 與 MCP 的編碼；資料平面不得配置 |

---

## 主要風險

現況見 [`docs/architecture.md`](../docs/architecture.md#主要風險)。

| 風險                                    | 影響                             | 緩解                                                                                          |
| --------------------------------------- | -------------------------------- | --------------------------------------------------------------------------------------------- |
| Dolby Vision 正確性                     | 色彩錯誤（P5 綠紫色偏）          | 早期建立 DV 測試語料；依規格自行實作，以 libplacebo 輸出比對；以 golden image 驗證            |
| 節點或使用者 shader 造成 GPU hang       | 卡頓／丟幀                       | command buffer 逾時偵測後 bypass 該節點；每個模組與 shader 的 signpost（GPU 時間的 bypass 見 [`docs/architecture.md`](../docs/architecture.md#主要風險)） |
| mpv shader 相容性                       | 輸出與 mpv 不同／無法編譯        | 以 libplacebo 語意為準；常見 shader 以 mpv 輸出做 golden image 回歸                           |
| 介面邊界劃分不當                        | 實作被迫繞過介面、或介面過度抽象 | 先以兩個以上實作驗證介面（如 VT + FFmpeg、Metal + VS）                                        |
| 藍牙／AirPlay 輸出延遲回報不準          | A/V 失步                         | 提供 `audio.delay` 手動補償；評估以 `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer` 實作另一個 `AudioOutput` |
| FFmpeg 安全性（畸形檔案）               | 崩潰／漏洞                       | Fuzzing                                                                                       |
| 授權違規（模型）                        | 無法散布                         | 神經網路模型新增前同樣依 `THIRD_PARTY_NOTICES.md` 審查                                        |
| 第三方模組同進程執行                    | 崩潰、卡住、以 Flow 的權限存取資料 | 安裝前確認並說明權限；載入中崩潰自動停用、播放中崩潰經 MetricKit 提示停用、安全模式；Community Modules 釘住版本與 sha256（見[外部模組](#外部模組)） |
| VapourSynth 同進程執行                  | plugin 或 Python 崩潰使 Flow 結束；與 Flow 的全域狀態衝突（見 [VapourSynth](#vapoursynth)） | 腳本錯誤以例外處理、不崩潰；記錄常見 plugin 的相容性；必要時改回 XPC helper，段的介面仍為 `FrameSource`，模組外不受影響 |
