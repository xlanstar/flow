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
| 音訊解碼     | AudioToolbox（AC-3、E-AC-3 等改由系統解碼）                                               | `FlowAudioToolbox`                            | 專利敏感格式優先交由系統                                            |
| 音訊輸出     | 空間音訊／多聲道                                                                          | `FlowAVAudio`                                 | AirPods 空間音訊                                                    |
| 字幕         | 點陣字幕：`libavcodec` 解碼為 RGBA                                                         | `FlowFFmpeg`                                  | 與文字字幕共用解碼路徑                                              |
| Dolby Vision | libdovi（RPU 解析）+ 自製 Metal reshaping／tone mapping                                    | `FlowDolbyVision`                             | 硬解只給 base layer，需要自行套用 RPU                               |
| 神經網路     | Core ML（ANE 優先，GPU 備援），輸入輸出為 IOSurface-backed `CVPixelBuffer`                | `FlowCoreML`                                  | ANE 省電且不佔 GPU；zero-copy                                       |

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
│   ├── FFmpeg/                  # 另含點陣字幕解碼與渲染
│   ├── AudioToolbox/            # AudioToolbox AudioDecoder
│   ├── Metal/                   # 另含 fallback 節點
│   ├── DolbyVision/             # libdovi RPU 解析 + reshaping 節點（依賴 Metal）
│   ├── Effects/                 # 去色帶、去交錯、動態 tone mapping（縮放器見 docs/architecture/modules.md#effects）
│   └── CoreML/                  # CoreMLRuntime、神經網路超解析／降噪節點
├── Vendor/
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

- **顯示幾何**：逐幀變化時由 Display Graph 依 `VideoFrame.geometry` 逐幀套用。
- **生命週期**：

  | 階段  | 方法                   | 執行緒               | 規則                           |
  | ----- | ---------------------- | -------------------- | ------------------------------ |
  | 重設  | `configure`            | 控制平面，元件暫停時 | `FlowEngine` 保證不與處理並行  |

### 解碼策略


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

現況（接上設定、加入與移除節點、根佇列、stage、generation 與 `reset`、落點、時間驗證、預讀、預算、bypass 與期限、沒有節點時、統計）見 [Frame Graph](../docs/architecture/rendering.md#frame-graph)。

- **參數變更**：目前參數改變即以新的實例重建段。待第一個不必重新求值即可換參數的節點類型再做（VapourSynth、SVP 的參數是腳本，換了就要重新求值），設計：`NodeType.update(_ nodes:with arguments:) -> Bool`（`FlowModuleAPI`，預設 `false`）；編譯時同一索引、同一類型的項目改呼叫它而非 `make`，回傳 `true` 即保證 descriptor、`SegmentRequirements` 與輸出規格不變，故不重建 chain，只以新 generation 從播放位置重新處理，段在 `reset()` 時讀新參數（見[節點類型與參數](#節點類型與參數)）。
- **格式**：段間一律傳 IOSurface-backed `VideoFrame`；預設維持原生 YUV（4K `rgba16Float` 一幀約 66 MB，不利預讀），節點可宣告需要線性 RGB，由下游 runtime 轉換。
- **顯示資訊**：框架不因顯示參數變化重新編譯 Frame Graph；節點若要依顯示參數決定輸出，自行訂閱唯讀 Property 並更新設定，走一般重新編譯流程。補幀等依刷新率決定輸出幀率的節點見[時間](#時間)。
- **預讀不足**：預讀深度見 [Frame Graph](../docs/architecture/rendering.md#frame-graph) 的預讀；高輸出幀率下記憶體上限使預讀低於約 0.2 s 時，改觸發落後降級（見 [Governor](#governor)）而非繼續縮短，目前只以 `videoFrameHighWater` 為下限。
- **GPU 爭用**：GPU 段與 display pass 共用 GPU，單一 command buffer 過長會延遲 display pass 而掉幀。待第一個出貨的昂貴 Metal 節點（如 AI-02）再做，設計：`Metal4FrameSegment` 從 commit 的 feedback 讀每幀的 GPU 時間，超過上限時之後的幀在節點之間切成多個 command buffer 依序 commit，display pass 可排在其間；單一節點超過上限時段無法再切。上限以該節點與 ShaderBench 實測 display pass 的延遲後決定，不先寫死。

### 時間

- **邊界**：keyframe seek 的起點與 EOF 處前後幀不足時，由 runtime 以邊界幀補齊。
- **依刷新率的輸出幀率**：補幀（AI-04）時再設計：節點從 `FlowEngine` 提供的 `最高刷新率 ÷ (k × rate)`（k 為正整數）候選中選輸出幀率，確保 `display-resample` 成立，也避免與刷新率互相追逐。
- **旋轉**：`TextureTransform` 另加 mpv `NAME_rot`，供在 `scale` 之前旋轉的 Display 節點。

### 節點類型與參數

現況（`NodeType`、`NodeParameter`、清單、正規化、編譯與檔案參數）見[節點類型與參數](../docs/architecture/rendering.md#節點類型與參數)。

節點模型重構（步驟見[實作計畫](implementation-plan.md#下一步建議順序)）：使用者 shader 只是來源不同的節點類型，與模組的 Display 類型進同一份清單，核心契約不留其專屬欄位。

- **類型與實例**：`NodeType.graph`（`.frame`／`.display`）決定實例進哪張圖，`render.node-types` 列出全部類型並帶 `graph`。實例是清單的一項 `{type, bypass, …參數}`：Frame 在 `render.frame-nodes`，Display 在 `render.display-nodes`（可保存），兩者共用項目格式與正規化，另一張圖的類型在編譯時略過。兩份清單對應兩張圖的順序語意（[ADR 4](../docs/architecture.md#架構決策)），且 `FramePlan.Node` 依項目索引比較，合為一份時加入 Display 實例會重建 Frame Graph。`ComponentRegistry` 另加 `unregister(_: any NodeType)`。
- **固定節點**：模組直接註冊、沒有實例參數的節點保留，用於獨占 hook 的候選（`render.scale` 等的選項）與以 Property 控制的常駐效果（`render.sharpen`）：單選是選單，清單的實例也不能以 `input.conf`、`cycle` 指定。實例的節點掛在 `scale`、`tonemap`、`dither` 時略過。固定節點的 id 重複註冊拋 `.duplicate`。
- **順序**：Frame 依清單。Display 依 hook；同一 hook 內先固定節點（偏好順序），再依 `render.display-nodes` 的順序排實例，同一實例的節點依 `make` 回傳的順序；核心以實例的索引排序，不經 descriptor（取代 `NodeDescriptor.userOrder`）。
- **建立**：Display 實例由核心在清單或類型改變時於背景（GCD，`make` 可阻塞）`make`，完成後連同固定節點交給 `DisplayBinding.setNodes`，期間舊節點照常；一次一個建置。`bypass` 的實例保留節點、不交給 plan，一組節點換新只通知一次。`make` 失敗與類型不存在同 Frame 清單，列在 `PlayerStatistics.nodes`。
- **沿用**：依序（1）同一次註冊（核心為每次註冊編號，重新註冊即不同）、參數相同的前一次實例，依清單順序各取第一個未用者，排序不重建；（2）其餘項目若前一次同一索引的實例為同一次註冊且未被取用，問 `update`；（3）否則 `make`。
- **參數變更**：Display 節點以 `NodeContext.arguments`（實例的參數，固定節點為空）在 `configure` 讀取。`NodeType.update(_ nodes:with arguments:) -> Bool`（預設 `false`；main actor、不阻塞）：參數改變時依「沿用」的順序問它，`true` 即沿用節點、descriptor 不變。Display 的 `update` 只回答節點能否經 `configure` 收新參數，不改 `encode` 讀的東西，隨後以新參數重新編譯，同節點讀的 Property 改變（見[SDK 與工具](#sdk-與工具)的每 plan 狀態）；Frame 見 [Frame Graph](#frame-graph) 的參數變更。不另設「即時」旗標。
- **身分與統計**：實例即清單索引；`PlayerStatistics.NodeStatus` 的 `entry` 指所在清單、`type` 為實例的類型（固定節點皆為 `nil`）。統計來自已套用的 plan，建立與準備期間落後清單，前端只在該列的類型與 `type` 相符時對應；略過原因以節點識別而非 id 對應；逾時 bypass 以實例為單位合計各 pass，只在該實例或固定節點讀的值改變時清除。移除 `NodeDescriptor.userOrder`、`userShader` 與 `NodeStatus.userShader`。
- **紋理名稱**：`savedTexture` 與 `bindings` 的非 hook 名稱依範圍解析：實例的節點為該實例，固定節點為其模組；綁定先找同範圍、再找全域最後存下者（相容 mpv 跨檔案的 `//!BIND`）。descriptor 與 ABI 不變。
- **遷移**：`FlowPlayer` 在套用設定檔前，把 `render.user-shaders` 的每個名稱改寫為 `render.display-nodes` 的一項（類型 `user-shader.<名稱>`，參數取 `render.user-shader-opts` 中該檔 `//!PARAM` 有的，`ENUM` 的索引轉為名稱；解析失敗的檔案不帶參數），刪除兩個舊鍵、不留別名；連結時寫到指向的檔案。讀不到、有語法錯誤或寫不進時不改檔，下次啟動再試。
- **覆寫匯入的檔案**：VapourSynth 腳本的匯入取代與編輯不重建使用中的段（見 [VapourSynth](../docs/architecture/modules.md#vapoursynth)）。要重建須補兩項：節點的身分含原始碼的版本（`FramePlan.Node` 只比較 entry、參數與 descriptor），與檔案內容改變時觸發重新編譯（`nodeFilesChanged` 只更新 `render.node-types`，名稱不變時值相同、不通知）。

### 節點編輯

現況（以清單編輯，[ADR 27](../docs/architecture.md#架構決策)）見[設定視窗](../docs/settings.md#設定視窗)。

- **「處理」頁面的重新設計**：頁面分成預先處理、使用者 shader 與流程三個概念不同的區段，難以理解節點的用法。需求：兩份清單的實例以一個檢視呈現，依執行順序（圖、hook、清單位置）並標出所在的圖與 hook；「+」依來源（各模組、使用者資料夾）列出全部類型，同一類型可加入多個實例；每個實例的參數、bypass、耗時與略過原因；說明 hook 與清單順序的關係；連到獨占 hook 的選擇（縮放器、tone mapping、dither）；檔案的匯入與類型的來源一起管理。重構期間只做最小修改：預先處理的「+」與設定搜尋只列 graph 為 frame 的類型；使用者 shader 區段外觀不變，改讀寫 `render.display-nodes`（勾選即加入實例、參數寫在實例上），統計依 `entry` 與 `type` 對應。
- **之後**：控制面板的 bypass 開關、流程的圖形化、組合存成預設（同 mpv profile）；契約支援多輸入節點（比較、分割畫面、遮罩）時再評估圖形編輯，清單為其退化檢視。

### Display Graph

對應 [`docs/architecture/rendering.md`](../docs/architecture/rendering.md#display-graph) 的 Display Graph 各小節。

#### Runtime 介面

節點（做什麼）、runtime（怎麼執行）、語言前端（怎麼寫）三者分離（[ADR 10](../docs/architecture.md#架構決策)）；Frame Graph 與 Display Graph 的契約見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)。

- **逐像素節點**：輸出像素只取決於輸入的同一像素、且不改尺寸的節點（YUV→RGB、線性化、tone mapping 等）於 descriptor 標示逐像素，可與相鄰步驟合併成同一個 pass；需讀鄰近像素或改變尺寸者為取樣節點。
- **能力即規則**：`DisplayRuntime` 改為依已排序的 hook 計畫建立 pipeline，內建步驟與 fallback 由它提供（runtime 的組合見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)）。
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
- **Matrix**：完整支援 BT.2020 CL、SMPTE 240M、YCgCo、ICtCp 等，不再近似。
- **線性光約定**：顯示線性（套用來源 EOTF），1.0 = SDR 參考白（203 nits，BT.2408），與 EDR 一致；兩張圖與所有模組共用。
- **亮度基準**：`CAEDRMetadata` 以 1.0 = 100 nits 為準，Graph tone mapping 以 1.0 = 203 nits（BT.2408）輸出；以實機 A/B（同一 PQ 灰階分別經兩條路徑，ScreenCaptureKit HDR 擷取比較）校準兩條路徑的亮度，必要時調整其中一方。

**幀排列**：`VideoPixelFormat` 擴充到所有平面配置，以既有的屬性描述（見[內建步驟](../docs/architecture/rendering.md#內建步驟)），屬性的值隨排列增加（如 RGB、alpha）。每種排列有實際的產生者才加入，附 plan golden 與端到端測試。

| 排列 | CoreVideo | 產生者 | 顯示端 |
| --- | --- | --- | --- |
| packed | `y416`、`v210`、`2vuy` | VideoToolbox ProRes 4444 with alpha | `y416` 為單張 `rgba16Unorm`；`v210` 需在 shader 解包 |
| packed RGB | `BGRA`、`b64a` | PNG、QTRLE | 同三平面 GBR，`yuvToRGB` 以 identity 只做 range 與位元深度 |
| alpha | `v0a8`、`y416`、`s4as` | VideoToolbox HEVC with alpha、ProRes 4444 | 待決定合成背景（黑、棋盤格或透明視窗，屬產品決策）；之前 alpha 一律捨去，畫面視為不透明 |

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

\*\* AV1 的 film grain 由 VideoToolbox 或 dav1d（在 CPU）套用（見[解碼策略](../docs/architecture/engine.md#解碼策略)）；改由此節點套用時 `VideoFrame` 須帶 grain 參數，並關閉解碼器的套用。

現況（各 hook 的排序、單選、綁定、平面、規格與縮放光域）見 [Hook Points](../docs/architecture/rendering.md#hook-points)，紋理命名空間（`BIND`、`SAVE`）見[紋理表](../docs/architecture/rendering.md#紋理表)，以下為其餘：

- **實例的排序**：同一 hook 內的實例依 `render.display-nodes`，獨占 hook 不收實例（見[節點類型與參數](#節點類型與參數)）。
- **RGB 來源**：`plane(rgb)`（同 mpv 只有 RGB 來源觸發）的節點讀合併的 R'G'B'；目前與 `plane`、`plane-scaled`、`native` 的節點一併略過。
- **縮放器分方向**：`render.scale` 同時用於升頻與降頻；mpv 另有 `dscale`（預設 hermite，降頻不振鈴），需要時加 `render.dscale`。
- **座標**：另加 mpv `NAME_rot`。
- **色彩轉換**：節點在 descriptor 宣告的色彩空間與 hook 不同時，`FlowGraph` 決定插入位置，轉換節點由 runtime 提供（現在略過該節點）。

#### 編譯

- **監控**：Display 節點的逾時 bypass 見[編譯](../docs/architecture/rendering.md#編譯)，改以實例為單位（見[節點類型與參數](#節點類型與參數)）；彙整的耗時另供 Governor 使用。

#### DisplayRuntime

1. **合併 pass**：依 `DisplayPlan` 把同一 pass 的步驟編成單一 kernel；Frame Graph 的 Metal 段同此規則。
   - 只含內建步驟：uber kernel 另以 function constant 開關各步驟（線性化、tone mapping、dither 等）。
   - 含 `Metal4PointwiseNode`：比照 sampler（見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)），以 static linking 與 `specializedName` 連入 `flow_display`，每個 hook 一個呼叫點（`flow_<hook>`，以 function constant 開關），不切 pass；同一 hook 的第二個節點，或 kernel 的固定步驟順序容不下時（如 gamma 光域 tone mapping 的 `linearize` 在 `scaled` 之後），才切開。組合多時背景編譯，就緒前比照「Pipeline cache」先執行未合併的 plan。
2. **只用 compute**：render 專屬功能的替代：
   - mpv fragment 型 hook 編成 kernel；`dFdx` 等微分以 quad shuffle 模擬，隱含 LOD 取樣改為 `level(0)`。
   - 字幕不畫四邊形，改取樣 overlay 紋理（見[字幕](#字幕)）。
   - 不用 MetalFX，縮放器以 kernel 實作（encoder 種類為 macOS 27 實測）：
     - 空間升頻（`MTLFXSpatialScaler`）：內部用 render pass，且無法併入 pass。
     - 時序升頻（`MTLFXTemporalScaler`）、時序降噪升頻（`MTLFXTemporalDenoisedScaler`）：只用 compute（Metal 4 版時序升頻另用 machine learning encoder），但需要渲染器產生的深度與運動向量，影片沒有；時序升頻以光流補足見[待決策](#metalfx-時序升頻是否作為-frame-graph-節點)。
     - 幀生成（`MTLFXFrameInterpolator`）：同樣需要深度與運動向量，且內部混用 render 與 compute。
3. **Pipeline cache**：內建步驟的背景預建見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)；另以 `MTL4Archive` 跨啟動持久化；首幀不等待選配節點：pipeline 未就緒時先 bypass，就緒後再啟用。
4. **計時**：各 pass 的抽樣計時見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)；Governor 上線時依其結果決策，合併的步驟共用一個量測值。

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

現況（`ExternalModule`、加入、`retire`、安全模式、分工、ABI 的入口、能力與結構、來源、載入、復原、安裝與「模組」頁面）見[外部模組](../docs/architecture/modules.md#外部模組)。第三方模組以 C ABI 在行程內載入，不限語言；不用 ExtensionKit、XPC 與 wasm，內建模組維持靜態連結，library validation 已停用（ADR 28）。

##### ABI

- **版本**：凍結 ABI 1 起保留 N 與 N−1 的 adapter；新增的欄位與函式各屬一個 capability，讀取端先看 capability、再以 `size` 檢查，不比較 minor 版號。
- **資料表示**：資料平面（`Packet`、`VideoFrame`、PCM、overlay、vsync、`DisplayTarget`、`DisplayCounters`）與媒體描述（`VideoFormat`、`AudioFormat`、`Track`、`ColorInfo`）為 struct，不配置。控制平面為 UTF-8 JSON：Property／Command 的值（同 `settings.json` 與 MCP 的 `PropertyValue` 編碼）、vocabulary 的描述、`NodeType` 的參數、`NodeDescriptor`、`NodeContext`、`DisplayPlan`、`player` 的 get、set、observe 與 event。JSON 只增加 key，讀取端忽略不認得的 key，語意的變更以 capability 區分。`FlowExternal` 以 `JSONSerialization` 手寫對應，`FlowModuleAPI` 不加 `Codable`（size）。
- **執行緒**：`async` 方法（`preparePipeline`、`FrameSource.next`）改為 completion，恰好呼叫一次、可在任何執行緒，adapter 以 continuation 接回。
- **兩階段開啟**：`FlowMediaSource` 加 `connect`（同 `MediaSource.connect()`，見[中斷](../docs/architecture/engine.md#中斷)）；ABI 0 的來源在 `open` 內完成連線，連線中無法取消。
- **涵蓋**：其餘元件：字幕 renderer、audio output、presenter、display、image 與 frame runtime（sampler、Frame Graph 的節點、`NodeType` 與 Property 見[節點與 Property](#節點與-property)）；另有 Command、按鍵綁定、`player`、UI（`NSView *` 交給 `register(_:name:title:nsView:)`）與計數器。presenter 與 display、frame runtime 先以 `x-` capability 提供。
- **Metal 4 節點**：`metal4` 的節點介面與 SDK 見[外部模組](../docs/architecture/modules.md#外部模組)；sampler 見[節點與 Property](#節點與-property)。

##### 節點與 Property

隨節點模型重構（見[節點類型與參數](#節點類型與參數)）做。各以新的 capability 追加，新 struct 從 `_r1` 起，`FlowComponentRegistry` 每次在結尾追加函式即修訂號加一；Swift 與 Rust SDK 各加對應的協定、bridge 與 `TestHost`，conformance 各加情境。

- **Property**（`vocabulary.property`）：`register_property` 收 JSON（name 以模組 id 加 `.` 開頭、type、default、savable、範圍或 choices、summary），轉為 `PropertyDescriptor`，隨模組停用撤銷；固定節點因此有開關與強度（同 `render.sharpen`）。
- **`NodeType`**（`node.type`）：`register_node_type` 與 `FlowNodeType`（title、graph、parameters 的 JSON，`.file` 不收；`make` 在 main actor 以外、可阻塞，經 Flow 的 `FlowNodeSink` 交出節點（`add_display_node`、`add_frame_node`，只在 `make` 期間有效、graph 不符即錯誤）；選用的 `update` 在主執行緒收 `make` 交出的節點 ctx 與新參數、不阻塞）；`NodeContext` 的 JSON 加 `arguments`。adapter 先檢查 `NodeType.parameterProblem`，有問題即回 `FLOW_ERROR_FAILED` 並說明，不交給註冊（其 `preconditionFailure` 只防內建類型的程式錯誤）。
- **Sampler**（`display.sampler.metal4`）：descriptor 的 `isSampler` 為 true 時，`runtime_interface` 為 `FlowMetal4Sampler`：`prepare` 填入模組持有到 `destroy` 的 `MTLLibrary`、函式名稱與選用的 function constants，`encode` 在 Render 執行緒寫 uniforms（不阻塞、不配置）。adapter 實作 `Metal4SamplerNode`，同 `FlowEffects` 以 static linking 連入 `flow_display`。runtime 的 pipeline 快取鍵改由節點提供（`Metal4SamplerNode.functionKey`，預設為型別與 id）：函式隨實例參數改變的節點把參數放進鍵；adapter 為模組 id、節點 id 與實例的參數，模組對同一組須給同一函式。先以原型確認：`flow-module build` 編出的 metallib 能否連入、不同版本的 Metal toolchain 能否連結與失敗的方式、經 C 傳入的 constants、Rust 與 C 交出的 library 的所有權；不可行就不做。
- **Frame Graph 的節點**（`frame.node`、`frame.node.metal4`）：只由 graph 為 frame 的類型經 `add_frame_node` 交出 `FlowFrameNode`；`metal4` 的介面 `FlowMetal4FilterNode` 同 `Metal4FilterNode`：接受的排列、`prepare`（背景、可阻塞，收輸入的 `FlowStreamSpec`：尺寸、排列、色彩與幀率，回傳輸出的）、`encode`（Frame Graph 的 task，一次一幀，不阻塞；`FlowMetal4FramePass` 帶輸入與輸出平面的紋理）與 `residency_set`。與內建的節點同一段：IOSurface（zero-copy）、command buffer、commit 與以 feedback 非同步等 GPU 完成皆由段負責，模組不 commit、不等待；pass 在堆疊組成，Flow 端每幀不配置。

##### Display

- **配對**：`metal4` 只接受 `FlowMetal` 的 presenter（`MetalPresenter` 為 internal）；外部 runtime 只接受經 C ABI 註冊的 presenter（`accepts` 收到其 handle 與 id，內建者 handle 為 `NULL`），通常為同一模組。外部 presenter 接內建 runtime 須 `FlowMetal` 開放 `MetalPresenter`，有需求時以 `presenter.metal4-destination` 加入。
- **Plan**：host 為每個 `DisplayPlan` 編號，只編碼一次 JSON（`FlowPlan`：`id`、`json`）；`makePipeline`、`isPipelinePrepared`、`preparePipeline`、`ImageRenderer.render`、`Presenter.apply` 傳 `FlowPlan`，`passTimes(for:)` 只傳 `id`。runtime 以 `id` 為快取的鍵。
- **內建步驟**：外部 runtime 以 `display.step.*` capability 宣告實作的內建步驟，adapter 轉為 `DisplayRuntime.supportedSteps`（見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)），故不必隨 Flow 新增的步驟升 ABI major。
- **節點**：共通的 `FlowDisplayNode` 與內建 `metal4` 的介面見[外部模組](../docs/architecture/modules.md#外部模組)。runtime 為模組自己的 id 時，host 把 `runtime_interface` 原樣交給同 id 的外部 runtime（屆時規定有效到 `destroy`）；外部 runtime 只收到經 C ABI 註冊、runtime id 相符的節點。
- **每幀**：`DisplayPipeline.render`、`PresenterClient.vsync`／`frameDidPresent` 與 `statistics` 皆為 struct，Render 執行緒上不配置；presenter 在 host 建立的 Render 執行緒以 `CFRunLoopGetCurrent()` 掛 display link。
- **Frame runtime**：`FrameSource` 雙向皆為 completion 的 vtable（`input` 由 host 提供）；每幀一次 continuation 的配置以 Micro 量測。

##### 載入

- **升級**：未載入過的模組升級不需重新啟動。
- **延遲載入**：manifest 以 `provides`（codec、scheme、runtime id）宣告元件；`scripts/bench.sh launch` 超出預算時改為先註冊代理 factory，第一次被選中才載入。
- **限制**：host 不加 `allow-jit`。自帶的 dylib 以 `@loader_path` 與不重複的 install name 連結：dyld 依 install name 重用已載入的 image（如 Flow 的 FFmpeg）。

##### 安裝

現況（`ModuleInstaller`、GitHub URL、檢查更新、「模組」頁面、確認與開啟 `.flowmodule`）見[安裝](../docs/architecture/modules.md#安裝)。

- **格式**：`Contents/Resources/` 的 String Catalog，`LocalizedStringResource` 以該 bundle 解析（其餘見[模組開發](../docs/module-sdk.md#flowmodule)）。
- **入口**：「模組」頁面另有 [Community Modules](#community-modules)。

##### Community Modules

- **清單**：`community/modules.json`，以 PR 審查；每筆釘住 `version`、附件 URL 與 sha256，並列 `id`、`name`、說明、`repository`、`license`、`abi`。官網建置時發布為 `https://flow.lanstar.dev/modules.json`，並產生列表頁。
- **檢查**：`bun test` 檢查 schema；macOS 的 CI 下載每個附件，比對 sha256 並以 `flow-module catalog lint` 驗證。
- **App**：「模組」頁面讀取清單（ETag；失敗時用 `~/Library/Caches/dev.lanstar.flow/` 的快取）；從清單安裝的模組（`source` 為 `catalog`）只依清單更新。

##### SDK 與工具

現況（`FlowModuleSDK`、`FlowModuleSDKTesting`、版本與同步、副本、測試模組、`flow-module` 與其發行）見 [SDK](../docs/architecture/modules.md#sdk)，作者的使用說明見[模組開發](../docs/module-sdk.md)。

- **`flow-module`**：另有 `catalog lint`（見 [Community Modules](#community-modules)）。
- **節點的每 plan 狀態**（節點模型重構中、外部節點的 capability 之前，新的 adapter 一開始就帶它）：`configure` 回傳每個 plan 的狀態，Flow 隨 plan 保存並傳給 `encode`，多模式節點不必以 atomic 共用、舊 plan 也不會讀到新值。節點讀的值（Property 或實例的參數）改變後，下一次編譯即使 plan 相同也建新 pipeline（PSO 取快取，同色彩調整），新狀態因此到 `encode`；沒建成 pipeline 的候選的狀態立即釋放。需改 `FlowModuleAPI` 的 `RenderNode.configure`、`NodeScheduler`、`DisplayCompiler` 與 ABI（capability `display.node.plan`：`FlowNodeTextures` 追加 `plan` 與 `plan_release`，`FlowMetal4NodePass` 追加 `plan`，雙方都列出時才讀寫；Flow 在主執行緒、GPU 用完該 plan 後 `plan_release`），各語言 SDK 的 `configure`／`encode` 一併改。
- **多語言 SDK**：契約只有兩份 ABI（`flow_module.h` 與 Shader ABI，正本與副本見 [SDK](../docs/architecture/modules.md#sdk)），各語言的 SDK（含 Swift）都只是它們的實作。
    - **目錄**：`SDK/conformance` 為規格與情境，`SDK/<lang>` 為 SDK（與已有的範本 `SDK/<lang>/template`）；Swift SDK 留在 `Packages/ModuleSDK`，以免 `flow-module-sdk` 的 subtree 歷史中斷。
    - **分層**：每個 SDK 分原始綁定（由 header 產生）、bridge（vtable、所有權、錯誤與 panic／exception 的轉換）與慣用 API（命名對齊 Swift SDK）三層。
    - **檢查**：各 SDK 的綁定以測試比對 layout 快照，並實作標準範例模組，以 `flow-module test --spec` 跑同一組情境（見 [SDK](../docs/architecture/modules.md#sdk)）；capability × 語言的矩陣由 conformance 的結果產生。
    - **語言**：適合不需 GC、可匯出 C 符號者：C、C++、Rust、Zig、Swift。Go 與帶 GC 的語言不直接支援（自帶的 runtime 難以在一個行程載入多份，且跨邊界的呼叫有成本）；腳本語言改由嵌入其 runtime 的模組執行。

### Module API

```swift
protocol ComponentRegistry {                    // 另加 register(_:) overload
    // 外部字幕來源；NodeType 的 overload 已在契約（另加 unregister，見節點類型與參數），FrameRuntime 沿用 NodeRuntime 的 overload
}
```

- **UI**：`ui` 現況見 [Module UI](../docs/architecture/modules.md#module-ui)。C ABI 的 `NSView *`（ABI 只用 Apple 保證穩定的 ObjC 型別）由 adapter 交給 `register(_:name:title:nsView:)`。
- **故障**：GPU 或 Frame Graph 段逾時時，立即 bypass 該節點或段並通知使用者，播放不中斷。

### 模組一覽

#### FFmpeg

- 另註冊 `FFmpegBitmapSubtitleRendererFactory`；`FFmpegSubtitleDecoderFactory` 另解碼點陣字幕（SUB-07）。
- **HLS**：現況見 [FFmpeg](../docs/architecture/modules.md#ffmpeg)。其餘：WebVTT 字幕 rendition（FFmpeg 9.0.2 的 hls demuxer 不送出 cue）；加密（AES-128 由 `MediaOpenerIO` 解密 `crypto` URL，SAMPLE-AES）；依頻寬切換 variant；開檔只讀所選 variant 的第一個 segment；`EXT-X-DISCONTINUITY` 的時間戳跳動（同 MPEG-TS 的 `ClockTimeline`）。FFmpeg 上游的 hls demuxer 接受未內建 protocol 的 URL 後拿掉 `scripts/ffmpeg-hls.patch`（2026-12 上游仍只開內建 protocol 的 URL）。

#### VideoToolbox

- **原生排列**：新編碼先不帶 `kCVPixelBufferPixelFormatTypeKey` 建 session，實測 VideoToolbox 的原生輸出，再只要求該排列；已知結果見[解碼策略](../docs/architecture/engine.md#解碼策略)。
- **HEVC RExt**：12-bit 硬解的原生排列待有 12-bit HEVC 硬解的晶片實測後再開放，之前回 `.none`、由 FFmpeg 軟解（M4 Max 沒有 12-bit 硬解，要求硬解時建立 session 即失敗）。
- **ProRes**：現況見[解碼策略](../docs/architecture/engine.md#解碼策略)；alpha（`y416`）上線後 4444 with alpha 改要求原生的 `y416`，保留 alpha。

#### Metal

- **Frame Graph 節點**：`Metal4FilterNode` 目前一進一出（現況見 [Metal](../docs/architecture/modules.md#metal)）；另支援時間窗（讀前後幀，`heldInputFrames` 隨之增加）與改幀率；連續節點合併成單一 kernel 見 [DisplayRuntime](#displayruntime)。
- **節點協定**：逐像素節點改實作 `Metal4PointwiseNode: ShaderNode`（同 `Metal4SamplerNode` 提供函式，不自行 dispatch），以便不切 pass。
- **內建節點**：色彩轉換與 chroma 升取樣改為節點形式；另加線性化、fallback 縮放器／tone mapping／dither、overlay 合成。

#### GLSL 與使用者 Shader

現況（匯入、`render.user-shaders`、`render.user-shader-opts`、兩種語言的編譯、快取、節點化與求值）見 [UserShaders](../docs/architecture/modules.md#usershaders)；`FlowGLSL` 只做語言前端（見 [GLSL](../docs/architecture/modules.md#glsl)），新增語言（如 Slang）只需新增對應的前端模組。以下為其餘：

- **類型**：`FlowUserShaders` 把每個匯入的檔案註冊為一個 Display 類型（id `user-shader.<檔名>`、title 為檔名、參數為 `//!PARAM`），移除檔案即 `unregister`，取代 `render.user-shaders` 與全域的 `render.user-shader-opts`（見[節點類型與參數](#節點類型與參數)）。一般與 `DYNAMIC` 參數改值時 `update` 回 `true`，`configure` 自 `NodeContext.arguments` 取值寫入 uniforms；`CONSTANT`／`DEFINE` 回 `false`，背景 `make` 新節點，完成前沿用舊的。同一 shader 可有多個實例，各自的參數與 storage。啟用時在背景解析各檔後註冊；解析失敗或參數不合 `NodeType.parameterProblem`（如 `//!PARAM type`）的檔案註冊為同 id、無參數、`make` 拋出原因的類型，原因因此列在統計。覆寫匯入即重新註冊，使用中的實例隨之重建。`make` 同步編譯（核心已在背景執行緒），記憶體中的 pipeline state 以弱參照快取、隨節點釋放。`ModuleFileList` 改以模組註冊、每個檔案附其類型 id，建置失敗改列在統計。

- **`.metal` 的 `//!BUFFER`**：MSL 的 struct 無法重現 std140（`float` 陣列元素間隔 16 bytes、`mat2` 的欄距 16 bytes）而不改變使用者看到的型別，須另訂 `.metal` 的配置規則（如資料依 MSL 的 struct 配置）；上線前略過該 shader。
- **相容性**：`input_size`、`NATIVE_CROPPED` 等在裁切上線後帶入裁切。固定的 `//!OFFSET` 由 `scale` 依輸出的 offset 補償；libplacebo 在 1:1 時不重取樣 luma、改移其他平面（實測），差異待查。運算式為了尺寸綁定未 `//!BIND` 的 `NATIVE` 等會多出合併的 pass，若成本可觀改由 `NodeContext` 帶各紋理的尺寸（契約變更）。
- **`.metal`**：放進產生的 struct 故不能宣告 threadgroup 記憶體與 program scope 常數；需要時改為由 kernel 傳入。
- **Pipeline**：首幀不等待：以 `Metal4DisplayRuntime` 的 pipeline cache 背景編譯。
- **與 mpv 的差異**：只掛在 Display Graph；`MAINPRESUB` 等同 `MAIN`（字幕於 `overlay` 合成）；`OUTPUT` 在 `overlay` 之前，不作用於字幕與 OSD（同 vo_gpu；libplacebo 在之後）。
- **參考實作**：除上列差異外，語意以 libplacebo 的 mpv shader 解析為準（只比對行為，不移植程式碼）。解析較嚴格處：區塊只在行首的 `//!` 結束、名稱須為 GLSL 識別字、`//!COMPONENTS` 為 1～4、`//!SIZE` 每維至多 65536、名稱重複即報錯；較寬鬆處：RPN 接受負數常數、`.metal` 的 `//!FLOW` 與第一個區塊之間可有其他文字（忽略）。未檢查、留給 runtime：紋理尺寸的 GPU 上限；`//!BUFFER` 資料長度與 std140／std430 配置是否相符在建置時檢查。`float` 參數未給 `//!MINIMUM`／`//!MAXIMUM` 時範圍為 `Float` 的有限極值，參數值一律先正規化（夾在範圍內、整數型別取整）再用於前置定義與運算式。

#### VapourSynth

現況見 [VapourSynth](../docs/architecture/modules.md#vapoursynth)（找 VS 與 Python、載入、`VSRuntime`、幀編號、重定時、輸出排列、節點類型 `vapoursynth.script`、腳本匯入與編輯、設定頁面與 plugin 清單）。

- **Seek 成本**：QTGMC 等重腳本的求值時間未量（開發機沒有 plugin，不在開發機上建置）；簡單腳本的量測與不沿用 VS 圖的理由見[成本](../docs/architecture/modules.md#vapoursynth)。若重腳本的求值超出 seek 的預算，改沿用 VS 圖（序號跨 generation 延續，來源 filter 在 generation 起點補邊界幀），前提是能確認舊 generation 的快取幀不會被取用。量法：在裝有 QTGMC 依賴（見下方節點）的機器上，於 `VapourSynthMeasurementTests` 加 `import havsfunc` 後 `havsfunc.QTGMC(video_in, Preset='Slower', TFF=True)` 的腳本，以其說明的 release 指令量 1080i 與 4K 的載入求值、keyframe 與 exact seek 的延遲中位數，與沒有節點時（keyframe 約 17 ms）及 `frameGraphFirstFrameTimeout` 比較，結果記到[成本](../docs/architecture/modules.md#vapoursynth)；超出預算才做沿用。
- **全域狀態**：未量的項目：VS plugin（ffms2、bestsource 等）連結 Homebrew 的 FFmpeg，與 Flow 隨附的 FFmpeg 同時載入（install name 不同，two-level namespace 下符號不衝突，但多佔一份記憶體，`av_log` 等全域設定各自獨立）；QTGMC 等常見 plugin 的相容性。
- **輸出排列**：浮點[幀排列](#內建步驟)上線後開放浮點輸出，不再轉換為整數（現況見[排列](../docs/architecture/modules.md#vapoursynth)）。
- **節點**：選配預設節點（QTGMC 等，宣告參數，以 `VapourSynthScript.arguments` 傳入腳本）。QTGMC 為去交錯，場序由幀帶入（`VideoFrame.fields`，見[核心協定](../docs/architecture/engine.md#核心協定)）、不另設 `TFF` 參數。依賴 havsfunc（Python 套件）與 plugin mvtools、znedi3 或 nnedi3、fmtconv；mvtools 不在 Homebrew，須自行建置，開發機上沒有，端到端測試待有這些依賴的機器。

---

## Player API

現況見 [`docs/architecture/player-api.md`](../docs/architecture/player-api.md)。

### Command／Property 系統

- **Property**：另有 `render.display-nodes`（取代 `render.user-shaders`、`render.user-shader-opts`，見[節點類型與參數](#節點類型與參數)）、`video.params.colorspace`、`render.governor`、`render.gpu-budget`、`video.aspect`、`audio.delay`、`display.refresh-rate`／`display.max-refresh-rate`（唯讀）；唯讀 `video.params`。
- **Command**：另有 `node.enable`、`screenshot`、`sub.add`。
- 對接：
  - App Intents／捷徑／AppleScript → 包裝常用 Command。

### 平台整合

- **視窗**：多視窗、浮動視窗、Spaces。
- **檔案存取**：播放紀錄（含歡迎視窗的最近播放）改以一般 bookmark 跟著移動、改名的檔案（不啟用 App Sandbox）。
- **最近播放的選單**（PLAT-13）：Dock 選單與「打開最近使用」與歡迎視窗同一來源（`PlaybackHistory.recent(limit:)`，見[平台整合](../docs/architecture/player-api.md#平台整合)），不用 `NSDocumentController` 的最近文件。
- **網路來源的帳號**：現況見 [Network](../docs/architecture/modules.md#network)，使用者與密碼只能寫在網址裡，並隨網址出現在 `playback.path`、錯誤的 `detail` 與 log。可改為伺服器要求時詢問並存入 Keychain，網址與以上各處不含密碼；詢問的 UI 屬產品決策，待定。
- **自動化**：App Intents、AppleScript、`flow://` 的其他動作（現有 `flow://open`，見 [`cli.md`](../docs/cli.md#url-scheme)），`flow` 讀取 Property 與等待播放結束；MCP `statistics` 隨 `PlayerStatistics` 補上統計 OSD 的其餘欄位（見[可觀測性](#可觀測性)）。
- **外接顯示**：多顯示器同時輸出。

---

## 音訊

現況見 [`docs/architecture/audio.md`](../docs/architecture/audio.md)。

### Passthrough

核心、契約、FFmpeg 的封裝與 `FlowCoreAudio` 的 HAL 獨佔輸出已實作（見 [Passthrough](../docs/architecture/audio.md#passthrough)），未在實機驗證（PLAY-16）：

- **無法驗證**：須接上能顯示輸入編碼的擴大機或電視，確認位元流逐位元送達；開發機（MacBook Pro 內建喇叭、AirPods）沒有列出 non-mixable 格式的裝置。Apple Silicon Mac 沒有內建光纖輸出，HDMI 驅動回報的格式（E-AC-3 需 192 kHz、TrueHD 需 8 聲道 192 kHz 的 HBR）、IOProc 的緩衝是否即 physical format 的 16-bit word，以及異常結束（崩潰、強制結束）後裝置的格式是否還原也須實機確認。步驟見[待實機驗證](implementation-plan.md#待實機驗證)。
- 驗證後在設定視窗加回 `audio.passthrough` 的開關。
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
| 31  | 節點類型加實例的單一模型：使用者 shader 為使用者資料夾提供的 Display 類型；Frame 與 Display 各一份實例清單；獨占 hook 仍為單選；實作後取代 ADR 27 | 使用者 shader 專屬清單與全域參數（ADR 27）；一份混合兩張圖的清單 | 來源不同不改變語意，模組與使用者 shader 共用參數、統計與 bypass，核心契約不留專屬欄位；兩份清單對應兩張圖的順序語意（ADR 4），加入 Display 實例不重建 Frame Graph |

---

## 主要風險

現況見 [`docs/architecture.md`](../docs/architecture.md#主要風險)。

| 風險                                    | 影響                             | 緩解                                                                                          |
| --------------------------------------- | -------------------------------- | --------------------------------------------------------------------------------------------- |
| Dolby Vision 正確性                     | 色彩錯誤（P5 綠紫色偏）          | 早期建立 DV 測試語料；依規格自行實作，以 libplacebo 輸出比對；以 golden image 驗證            |
| 節點或使用者 shader 造成 GPU hang       | 卡頓／丟幀                       | command buffer 逾時偵測後 bypass 該節點；每個模組與 shader 的 signpost（GPU 時間的 bypass 見 [`docs/architecture.md`](../docs/architecture.md#主要風險)） |
| mpv shader 相容性                       | 輸出與 mpv 不同／無法編譯        | 以 libplacebo 語意為準；常見 shader 以 mpv 輸出做 golden image 回歸                           |
| 介面邊界劃分不當                        | 實作被迫繞過介面、或介面過度抽象 | 先以兩個以上實作驗證介面（如 VT + FFmpeg；`FrameRuntime` 見 [`docs/architecture.md`](../docs/architecture.md#主要風險)） |
| 藍牙／AirPlay 輸出延遲回報不準          | A/V 失步                         | 提供 `audio.delay` 手動補償；評估以 `AVSampleBufferAudioRenderer` + `AVSampleBufferRenderSynchronizer` 實作另一個 `AudioOutput` |
| FFmpeg 安全性（畸形檔案）               | 崩潰／漏洞                       | Fuzzing                                                                                       |
| 授權違規（模型）                        | 無法散布                         | 神經網路模型新增前同樣依 `THIRD_PARTY_NOTICES.md` 審查                                        |
| 第三方模組同進程執行                    | 崩潰、卡住、以 Flow 的權限存取資料 | Community Modules 釘住版本與 sha256（見[外部模組](#外部模組)；安裝前確認與崩潰的復原見 [`docs/architecture.md`](../docs/architecture.md#主要風險)） |
| VapourSynth 同進程執行                  | plugin 或 Python 崩潰使 Flow 結束；與 Flow 的全域狀態衝突（見 [VapourSynth](#vapoursynth)） | 腳本錯誤以例外處理、不崩潰；記錄常見 plugin 的相容性；必要時改回 XPC helper，段的介面仍為 `FrameSource`，模組外不受影響 |
