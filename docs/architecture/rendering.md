# 渲染

> Display Graph 的設計，以及從檔案讀取到畫面顯示的完整流程；以程式碼為準。總覽見 [`architecture.md`](../architecture.md)。

## 概觀

Display Graph 每 vsync 最多執行一次，一進一出、不得阻塞、不依賴未來幀；由 `FlowGraph` 編譯成 `DisplayPlan`，由 `FlowMetal` 執行。只含 `DisplayRuntime` 提供的內建步驟，融合為 1 個 compute pass（[ADR 16、17](../architecture.md#架構決策)）。沒有 [Frame Graph](#frame-graph) 時解碼器輸出直接進 `FrameQueue`，如下圖。

```mermaid
flowchart LR
    Dec["VideoDecoder"] -->|"VideoFrame<br/>(IOSurface CVPixelBuffer)"| Sink["VideoFrameSink"]
    Sink --> L["SeekLandingFilter"]
    L --> W["FrameQueueWriter"]
    W --> FQ["FrameQueue"]
    FQ --> RL["RenderLoop<br/>(Render thread)"]
    RL -->|"render(frame, overlay, for: vsync)"| DP["DisplayPipeline<br/>(Display Graph)"]
    DP --> Drawable["CAMetalDrawable"]
```

## 執行緒與元件

| 執行緒 | 元件 | 工作 |
| --- | --- | --- |
| Main | `PlayerSession`、`DisplayOutput`、`DisplayBinding`、`DisplayCompiler`、`MetalVideoView`、`MetalLayerPresenter`（layer 設定） | 控制平面：編譯 Display Graph、建立 pipeline、更新 `DisplayTarget`；不編譯 pipeline state |
| 背景 task | `DisplayBinding` 的準備 → `DisplayRuntime.preparePipeline` → `Metal4Context` | 準備 plan：編譯它第一次需要的 pipeline state（見[編譯](#編譯)） |
| `Flow.Demux` | `DemuxWorker` + `FFmpegDemuxer` | 讀 packet 進 `PacketQueue` |
| `Flow.VideoDecode` | `VideoDecodeWorker` + `VTVideoDecoder` | 送 packet 給 VideoToolbox；EOF `drain` 時由 `FrameReorder.finish` 推入剩餘幀 |
| VideoToolbox callback | `FrameReorder` → `VideoFrameSink` → `SeekLandingFilter` → `FrameQueueWriter` | 依 POC 排序、修正 PTS 後推進 `FrameQueue`，發布各世代的首幀與結束 |
| `Flow.Render` | `CAMetalDisplayLink` → `PresenterBridge` → `RenderLoop` → `Metal4DisplayPipeline` → `FrameSubmitter` | 每個 vsync 選幀與 overlay（見[字幕](subtitles.md#overlay-佇列)）、編碼、提交 |
| GPU／Metal feedback | `Display.metal`（compute kernel `flow_display`）、`FrameSubmitter` 的 commit feedback、`PresentationLog` | 執行 pass；commit feedback 回報 GPU 時間與錯誤（`MetalDisplayStatistics`，每個 connection 一份；抽樣見 [DisplayRuntime](#displayruntime) 的計時），`PresentationLog` 回報實際顯示時間 |

`DisplayOutput` 擁有 Render 執行緒、attach 的 surface、presenter、與它配對的 runtime 及 `DisplayConnection`、`PresenterBridge`（後四者合為 `DisplayRoute`），與 `PlayerSession` 同壽命；`DisplayBinding` 每次載入建立，擁有該媒體的 `RenderLoop` 與 `DisplayCompiler`：compiler 持有目前的 `DisplayPlan`，編譯並依序嘗試候選 plan（見[編譯](#編譯)）；binding 把新 pipeline 交給 Render 執行緒、交出 `FrameRateRange`，並在 pipeline 建好後套用 plan 的輸出、把 `OverlayTarget` 交給字幕（見 [Overlay 佇列](subtitles.md#overlay-佇列)）。`DisplayRoute` 的 `ConnectionBindings` 記錄經同一個 connection 繪製的 binding（被取代的載入與下一個可能重疊），最後一個解除時呼叫 `releaseIdleResources`（見 [Runtime 介面](#runtime-介面)）。

`VideoFrameSink` 濾掉舊世代的幀，`SeekLandingFilter` 再暫存落點前的幀（exact seek 與[逐幀](engine.md#逐幀)），交給寫進 `FrameQueue` 的 `FrameQueueWriter`，由它發布各世代的首幀（`videoReady`）與結束（`videoEnded`）。前兩者的下游是泛型參數 `VideoFrameWriter`（`SeekLandingFilter` 與 `FrameQueueWriter` 都實作），不用 existential。`RenderLoop` 組合下列元件，都只在 Render 執行緒使用：

| 元件 | 工作 |
| --- | --- |
| `DisplayTimebase` | 每個 vsync 讀一次時鐘，算出顯示時的媒體時間；時鐘停住時交給 `SyncController` 起播（見[時鐘與 A/V 同步](engine.md#時鐘與-av-同步)） |
| `DisplaySync` | 有 cadence 時依 vsync 的呈現時間計數刷新格線；`display-resample` 鎖定時給出格線的時間並推進時鐘（見[時鐘與 A/V 同步](engine.md#時鐘與-av-同步)） |
| `FrameScheduler` | 以 `FrameSelector` 選到期的幀（`display-resample` 鎖定時依 `DisplaySync` 的格線），計丟幀；vsync 停住時由 `catchUp` 消耗到期的幀，計隱藏幀；`render` 回傳 `deferred` 的幀未繪製即被同一 generation 的幀取代時也計為丟幀，`catchUp` 選的幀則計為隱藏幀（seek 捨棄的皆不計） |
| `FrameStepper` | 時鐘停住時處理往前逐幀：取佇列的下一幀、經 `SyncController` 把時鐘停在它，佇列空時等待解碼器（見[逐幀](engine.md#逐幀)）；vsync 與 `catchUp` 共用，`catchUp` 取的幀同樣不繪製 |
| `OverlayLayers` | 每個 overlay 層（字幕）一個固定欄位的值型別，依顯示時間選取（見[字幕](subtitles.md#overlay-佇列)） |
| `VideoProgress` | 發布選到的幀（`shownFrame`，往回逐幀的起點，`catchUp` 選到與往前逐幀時也發布）、已顯示（`displayed`）、已排空（`videoDrained`）與落後程度（`videoLag`） |
| `VSyncControl` | 啟停 presenter 的 vsync 與備援 timer（見[閒置與停頓](#閒置與停頓)） |

Render 執行緒為軟即時（見[執行緒分級](engine.md#執行緒分級)）：

- `CAMetalDisplayLink` 加入 Render 執行緒的 run loop，callback 才在 Render 執行緒執行。
- drawable 取自 `CAMetalDisplayLink.Update.drawable`；不呼叫 `nextDrawable`，它會阻塞到有空的 drawable（最長 1 秒）。例外是第一幀：
    - 經 link 的 drawable 在 callback 後約 41 ms（120 Hz）、50 ms（60 Hz）上屏，`preferredFrameLatency` 不改變它；立即 present 的 drawable 約 27 ms（120 Hz，M4 Max，macOS 27.2）。
    - 故 presenter 畫出第一幀後才建立 link：之前的 vsync 來自 Render 執行緒 run loop 上以名目間隔觸發的 timer，drawable 取自 `nextDrawable` 並立即 present（PERF-02）。此時沒有 link 的 drawable 在使用中，`nextDrawable` 不等待；同一時間只有一條路徑，每個 vsync 一個 drawable；畫出第一幀的 vsync 中停止 vsync 時（如暫停載入），link 建立即為暫停（PERF-04）。
- drawable 數量由 `CAMetalDisplayLink` 決定，不受 `maximumDrawableCount` 與 `preferredFrameLatency` 影響：60 Hz 以下 4 個、120 Hz 5 個（M4 Max，macOS 27.2）。
- 新 `CAMetalLayer` 最先 present 的兩個 drawable，presented handler 回報 `presentedTime` 0，螢幕擷取（ScreenCaptureKit）顯示它們照常上屏（M4 Max，macOS 27.2）。未處理時第一個載入的首幀與起播後的第一幀都不經 `PresentationLog` 回報，`Present` signpost、`framesPresented` 與延遲估計都漏掉它們，`launch` 量到的首幀因此晚約 85 ms。故 `MetalVideoView` 進入視窗、layer 已有 device 且尚無 plan 時，`MetalLayerPresenter.primeLayer` 在背景先 present 兩個未繪製的 drawable（新配置的為全零，`bgra8Unorm` 即黑色）；drawable 尺寸此後才由 plan 決定。它們 present 前，第一幀的 timer 不發 vsync，黑畫面不會蓋住首幀。
- 不等 GPU 完成：在 GPU 上的幀以 slot 限制，滿了即 skip（見 [`Metal4DisplayPipeline.render`](#metal4displaypipelinerender)）。

## Frame Graph

Frame Graph 在解碼器與 `FrameQueue` 之間，依 PTS 順序 pull、領先播放位置執行，可讀前後幀、改幀率；由 `FrameRuntime` 的段組成。

```mermaid
flowchart LR
    Dec["VideoDecoder"] --> Sink["VideoFrameSink"] --> Root["RootFrameQueue"]
    Root -->|next| S1["段 1"] -->|next| S2["段 2"]
    S2 -->|next| L["SeekLandingFilter"] --> W["FrameQueueWriter"] --> FQ["FrameQueue"]
```

- **串流**：一切皆 `FrameSource`（`spec`、`next()`、`reset()`）；核心一次只呼叫一個 `next()`，`reset()` 只在兩次呼叫之間（見 Stage），故只有這兩者存取的狀態不必上鎖。每個 seek generation 是一段獨立串流，從落點的關鍵幀開始、`next()` 回傳 `nil` 結束；總幀數與時長可未知。
- **編譯**：`FlowGraph` 把 `render.frame-nodes` 編成 `FramePlan`：依使用者順序，連續同 runtime 的節點合為一段，略過的項目附原因。`FrameChain.build` 依序 `makeSegment`，前一段即下一段的輸入；`makeSegment` 拋錯，或輸出的排列不在下一段（最後一段為 `DisplayRuntime.acceptedPixelFormats`）接受的範圍內時略過該段：排除其項目後重新編譯，相鄰同 runtime 的段因此合併。略過後的第一段（沒有段時為顯示端）不接受解碼器的排列時，不略過它，改經 `VideoPathFactory` 換用輸出其排列的解碼器，同載入時的協商。`makeSegment` 可阻塞，在 cooperative pool 外的 GCD global queue 執行（不共用序列 queue，阻塞的段不拖住下一個媒體）；每次呼叫至多等 `frameGraphFirstFrameTimeout`（見期限），超過時不等它返回，略過該段（`not built within …`）並重新編譯，被放棄的建立在該呼叫返回後停止、釋放已建立的段；呼叫不返回時，它佔用的 GCD 執行緒與收到的 `input`（往上游到根佇列）一直不釋放。runtime 須容許同時呼叫。載入與重建因此不會一直等卡住的段，首幀仍經過其餘的段。
- **接上設定**：`PlayerSession` 載入時取 `render.frame-nodes`；它、`render.node-types` 或註冊的元件改變時，在 `PipelineCommandQueue` 重新編譯（執行前的改變合為一次），plan 相同（同樣的項目、參數、節點與 runtime）時不重建；plan 不含 `PlayerNodeType.files`，匯入新檔不重建。plan 不同時清除先前 bypass 的項目：解碼器的輸出在新的第一段接受的範圍內、且其 `heldFrames` 不小於新 plan 的 `decoderHeldFrames`（或解碼器自管 pool，`usesHeldFrames` 為 `false`）時，只在背景重建段，期間舊的段照常處理；否則（加入第一個或移除最後一個節點、新的第一段不接受解碼器的輸出、預算變大）由 `VideoPathFactory` 建立新路徑（解碼器與根佇列，或直接寫入 `FrameQueue` 的解碼器），期間舊路徑照常處理，再停下舊的、換上新的。顯示 runtime 改變（見[啟用與停用](modules.md#啟用與停用)）時同樣依新的 `acceptedPixelFormats` 與 `maxFramesInFlight` 重建。兩者都經換用解碼器的路徑（`restartDecoding`）以新 generation 從播放位置重新處理，Display Graph 經 `DisplayBinding.setSource` 收最後一段的 `StreamSpec`，只有 `frameRate`、`timeGrid` 不同時不重編 plan，只更新 `FrameRateRange` 與 `RenderLoop` 的停頓間隔、名目幀長。
- **根**：有段時 `VideoFrameSink` 寫入 `RootFrameQueue`（`VideoFrameWriter`），它也是第一段的輸入；spec 為 `VideoFormat` 加解碼器的排列，解碼器與第一段的 `SegmentRequirements.pixelFormats` 協商。佇列達高水位時 Video decode 執行緒照常暫停，第一段取到低水位時喚醒它（見[批次喚醒](engine.md#批次喚醒)）；demux EOF 後 `drain`，排空即回傳 `nil`。根只丟棄舊 generation 的幀，遇到較新的 generation，或換用的解碼器改變了排列（段不是為它建立的）時即結束本次 pull。
- **Stage**：`FrameGraphStage` 為 `MediaPipeline` 的 `PipelineStage`，由 supervisor task 一次處理一個 generation：取消進行中的 pull task 並等它結束，同樣在 pool 外由根往下呼叫各段 `reset`（可能重建狀態，如 VS 圖），再以新 task pull 最後一段，經 `SeekLandingFilter` 寫入 `FrameQueueWriter`（仍由它發布首幀與結束）。不屬熱路徑，可使用 Swift Concurrency、上鎖與配置；段須在 task 取消後盡快返回，seek 會等它。
- **預讀**：前以根佇列、後以 `FrameQueue` 隔離；pull task 把 `FrameQueue` 補到預讀深度以吸收段的延遲抖動：最後一段輸出的 `EngineConfiguration.frameGraphPrereadSeconds`（0.5 s，幀率未知時以 30 fps 計），且這些幀不超過 `frameGraphPrereadBytes`（256 MiB），介於 `videoFrameHighWater` 與 `VideoFrameBudget.maxPrereadFrames`（63）之間；如 1080p24 為 12 幀、1080p60 為 30 幀、4K 10-bit 為 10 幀。每次建立 chain 時依其輸出重算。根佇列的高水位仍為 `videoFrameHighWater`。
- **喚醒**：pull task 寫到預讀深度即以 `FrameQueue.waitForRefill` 暫停，Render 執行緒取到預讀深度減一批（`videoFrameHighWater − videoFrameLowWater`，同解碼器的批量）時 resume 它的 `UnsafeContinuation`（`TaskWakeup`，每批一次）：不配置、不阻塞，Micro `RenderLoop.vsync.frameGraph` 為 0 次配置。暫停時補滿 `FrameQueue` 即停止。`FrameQueue` 記錄寫入者是 Video decode 執行緒還是 Frame Graph 的 task（換路徑時切換），只在前者時喚醒 Video decode 執行緒。
- **落點**：`SeekLandingFilter` 在最後一段之後，依輸出 PTS 判斷（exact seek 與[逐幀](engine.md#逐幀)）；根把落點前的幀照常送入，讀前後幀的段不缺幀。往回逐幀因此以最後一段輸出的幀為準。
- **時間**：輸出幀自帶 `pts`／`duration`，段的 `spec.frameRate` 與輸入不同即為重定時的段；`SegmentInput` 給其輸出的 `spec.timeGrid` 為空，其他段沿用輸入的（見[核心協定](engine.md#核心協定)）。每段的輸入經 `SegmentInput`，以 `FrameTimeValidator` 驗證輸出：PTS 嚴格遞增；自第一個輸入幀起算，輸出的結尾領先輸入至多一個輸出幀，落後至多一個輸出幀加 `heldInputFrames + 1` 個最長的輸入幀；generation 結束時兩者相差至多最後一個輸出幀。
- **輸出**：最後一段的 `StreamSpec` 是 Display Graph 的來源（`VideoTrackPlayback.source`），其 `pacingRate` 決定 `FrameRateRange`（見[刷新率](engine.md#時鐘與-av-同步)），`frameRate` 決定 `RenderLoop` 的停頓間隔、名目幀長，播放中改變（重建或 bypass）時一併更新。
- **幀數預算**：見[幀數預算](engine.md#幀數預算)；核心以 `makeSegment` 的 `maxHeldFrames` 交給各段。
- **失敗與 bypass**：段的 `next()` 拋錯、超過期限或違反時間驗證時，記下原因（`FramePlan.skipped`，log），排除該段的項目後在背景重新建立，再以 `PipelineEvent.frameGraphRebuilt`（帶當時服務的 generation）經換用解碼器的同一路徑（`restartDecoding`）以新 generation 從播放位置重新處理，並以 `DisplayBinding.setSource` 傳入新的輸出規格；事件處理前已有較新的 generation（如 seek）時只 `setSource`。事件處理前 stage 不 pull 較新的 generation，`FrameQueue` 因此不混入規格不同的幀。換用的解碼器輸出不同排列時同樣重新建立，換用開始的 generation 即由新的 chain 處理。重新建立的第一段不接受解碼器的排列時，事件改由控制平面建立新路徑（同編譯），沿用排除的項目與統計，再以新 generation 從播放位置重新處理。
- **期限**：核心以 suspending 時間（Mac 睡眠不計）量段自己的時間，不含等待根的時間，沒有段在執行時不輪詢，每次至多睡一幀的期限（首幀期間開始的 pull 不錯過自己的期限）；generation 的首幀（可能含求值腳本）與每次 `makeSegment` 為 `EngineConfiguration.frameGraphFirstFrameTimeout`（10 s），之後各幀為 `frameGraphFrameTimeout`（1 s）；兩者遠高於 VapourSynth 的量測（簡單腳本求值 1–50 ms，4K 每幀含複製至多約 5 ms），只攔下卡住或遠慢於即時的段。逾時時取消 pull task，bypass 當時執行中的段。
- **沒有節點時**：`render.frame-nodes` 編譯後沒有段，就不建 stage 與根佇列，`VideoFrameSink` 照舊經 `SeekLandingFilter` 寫入 `FrameQueueWriter`，路徑同上方[概觀](#概觀)；`FrameQueue` 每次取出讀喚醒的水位（原子值，解碼器寫入時為 `videoFrameLowWater`），取到它時多讀兩個原子值（Frame Graph 的 task 是否在等、寫入者是誰）。段在播放中都被略過時，stage 直接 pull 根。
- **統計**：`PlayerStatistics.frameSegments` 每段一項：runtime、節點、bypass 原因、輸出幀數、核心量的累計耗時（段自己 `next()` 的 suspending 時間，不含等上游，含段內的複製與轉換，runtime 不另回報）與輸出的幀率（段的 `spec.frameRate`）。計數只增不減：bypass 的段保留其列，重建後同一組項目的段接續計數，`render.frame-nodes` 改變時從 0 開始。`prereadFrames` 為 Frame Graph 已處理、在 `FrameQueue` 等待顯示的幀數；`nodes` 依序列出 `render.frame-nodes` 各項的節點、所在段（bypass 的節點為其段）或略過原因。統計 OSD 每段一列（節點、兩次讀取間的每幀耗時與重定時後的幀率，或 bypass 原因），略過的項目各一列；OSD 的值不換行，原因只取第一行、超過 48 字以「…」截斷（Display Graph 的列亦同），完整原因見「處理」頁面；MCP `statistics` 同欄位、原因完整；「處理」頁面見[設定視窗](../settings.md#設定視窗)。
- **縮圖**：不套用 Frame Graph。

## 節點類型與參數

使用者加入的是節點類型，清單每一項以參數建立一個實例：Frame Graph 的在 `render.frame-nodes`，Display Graph 的在 `render.display-nodes`（依類型的 `graph`）；同一類型可有多個實例（如兩個 VapourSynth Script 各用不同腳本、同一使用者 shader 以不同參數用兩次）。類型只差在來源：模組提供的（含第三方模組經 C ABI 註冊的，見[外部模組](modules.md#外部模組)），或使用者匯入的檔案（使用者 shader，見 [UserShaders](modules.md#usershaders)），核心不分。模組固定提供、沒有各自參數的節點（縮放器、銳化）照舊以 `register(_: any RenderNode)` 註冊（`render.scale` 等依 `descriptor.id` 選擇，id 重複時拋 `.duplicate`）、以全域 Property（`render.sharpen`，可以 `input.conf`、`cycle` 操作，清單的實例不能）設定；`render.node-types` 只列 `NodeType`。

```swift
// FlowModuleAPI；經 ComponentRegistry.register(_:) 註冊，id 重複時拋 .duplicate
public protocol NodeType: Sendable {
    var id: String { get }                       // 清單項目的 type，如 vapoursynth.script
    var title: LocalizedStringResource { get }
    var runtime: RuntimeID { get }
    var graph: NodeGraph { get }                 // 實例所在的圖：.frame（預設）或 .display，不必 make 即知
    var parameters: [NodeParameter] { get }
    var isAddable: Bool { get }                  // false 時由模組自己寫入（如 SVP），前端不列為可加入；預設 true
    /// main actor 以外的任何執行緒，可同時多個、可阻塞；參數（不含 type、bypass）已依 parameters 正規化。一個實例可為多個節點
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode]
    /// main actor、不可阻塞：參數改變時 make 的節點能否沿用；預設 false
    @MainActor func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool
    func files(for parameter: String) -> [String] // `.file` 參數已匯入的名稱；預設為空
}

// FlowPlayerAPI
public struct NodeParameter: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case number(ClosedRange<Double>, isInteger: Bool)
        case bool
        case choice([String])
        case file(extensions: [String])          // 值為已匯入項目的名稱
    }
    public var name: String                      // 清單物件的鍵
    public var title: LocalizedStringResource
    public var kind: Kind
    public var defaultValue: PropertyValue
}
```

- **清單**：`render.frame-nodes` 與 `render.display-nodes` 為物件陣列（`[{type, bypass, …參數}]`），共用項目格式與正規化，可保存、只寫在 `settings.json`，不做單檔覆寫；值為 `PropertyValue.object`（鍵有序），`settings.json`、MCP 與正規化依類型的參數驗證，不用 mpv `vf` 的字串語法（需要跳脫規則）。唯讀的 `render.node-types` 列出已註冊的類型（`PlayerNodeType`，含 `graph`），模組啟用、停用時更新。兩份清單對應兩張圖的順序語意（[ADR 4](../architecture.md#架構決策)），且 `FramePlan.Node` 依項目索引比較，合為一份時加入 Display 實例會重建 Frame Graph。
- **正規化**：`FlowController` 寫入清單時依 `render.node-types` 中類型的 `parameters` 處理（`PlayerNodeType.normalize`），規則同其他 Property：數值超出範圍取最近的值，型別不符改用預設值並列入設定問題（`SettingsIssue.invalidParts`，如 `[0].radius`）；缺的參數補預設值，`bypass` 缺時為 `false`；沒有字串 `type` 的項目使整個值無效；未知的鍵與不存在的類型原樣保留。類型晚於清單出現時（模組後啟用），各層的值依新類型重新正規化。模組的參數由 `NodeType.parameterProblem` 檢查（重名、`type`／`bypass`、數值範圍不是有限值或整數超出 `Int`、預設值不合其種類），註冊時不合即停止。
- **編譯**：引擎只把類型的參數（依名稱）交給 `make`；`bypass` 為 `true`、類型不存在（模組已停用）、類型的 `graph` 為 `.display`（不呼叫 `make`）、`make` 拋錯或沒有節點的項目略過並附原因，`descriptor.placement` 不是 `.frame` 或 runtime 不是 `FrameRuntime` 的節點同樣略過（見 [Frame Graph](#frame-graph)）。參數改變使 plan 不同，以新的實例重建。
- **Display 實例**：`DisplayNodeInstances`（`FlowEngine`，與媒體無關，由 `PlayerSession` 擁有）在 `render.display-nodes` 或註冊的類型改變時（同一個 main actor 回合的註冊合併為一次，撤銷後重新註冊的類型因此不先略過）建立各項的節點，完成後連同模組註冊的節點一次交給 `DisplayBinding.setNodes`（見 [Hook Points](#hook-points) 的節點變更），期間舊節點照常。類型不存在、`graph` 為 `.frame`（`frame node type in the Display list`）、`make` 拋錯、沒有節點或有 Frame Graph 節點的項目略過並附原因；`make` 失敗的項目到清單或類型改變時才再 `make`，其他元件改變不影響。
    - **沿用**：依序（1）同一次註冊（`ComponentStore.registrations` 的編號，重新註冊即不同）、參數相同的前一次實例，依清單順序各取第一個未用者，排序不重建；（2）其餘項目若前一次同一索引的實例為同一次註冊且未被取用，問 `update`，`true` 即沿用；（3）否則在 main actor 以外依序 `make`（可阻塞）。
    - **一次一個**：建置期間的變更使它在下一項之前停止，已建立的節點在背景捨棄，結束後以最新的清單重建。
    - **bypass**：`bypass` 的項目照樣建立節點（如使用者 shader 仍會編譯），但不進 plan，切換時不重建節點。略過原因一律為 `bypassed`，類型不存在、`make` 拋錯或先前逾時 bypass 的亦然。
- **參數**：實例的參數經 `NodeContext.arguments` 交給 `configure`（模組註冊的節點為空）。`update` 回 `true` 時節點不變，以新參數重新編譯，同節點讀的 Property 改變（見 [Hook Points](#hook-points) 的參數）；`update` 只回答能否經 `configure` 收新參數，不改 `encode` 讀的東西。
- **身分與統計**：實例即清單索引：`PlayerStatistics.NodeStatus` 的 `entry` 為所在清單的索引、`type` 為實例的類型（模組註冊的節點皆為 `nil`）；`savesTexture` 為只以 `savedTexture` 存下紋理、本身不改變畫面的節點；沒有節點的 Display 項目 `hook` 為 `nil`，列在 Display Graph 的節點之後，沒有影像時也列出（如編譯失敗的 shader），只在項目改變時重算。統計來自已套用的 plan，建立與準備期間落後清單，前端只在該列的類型與 `type` 相符時對應；略過原因以節點的識別對應（同一類型的實例節點 id 相同）。
- **檔案參數**：只引用已匯入的腳本與 shader（以匯入時的名稱，`""` 為未選），不收任意路徑（含 `/` 或以 `.` 開頭的值無效）：清單可經 MCP、CLI、`flow://` 寫入，收路徑等於讓它們執行任意 Python。匯入只在介面以開檔或拖放進行；`NodeType.files(for:)` 列出已匯入的名稱，`render.node-types` 的 `PlayerNodeType.files` 依參數名稱帶出，匯入經模組的 `NodeFileImporter`（見 [Module UI](modules.md#module-ui)）。

## Display Graph

### Runtime 介面

核心只定義 runtime 介面，不依賴任何 GPU API（[ADR 12](../architecture.md#架構決策)）。runtime 依需要組合 `DisplayRuntime`、`ImageRuntime`、`FrameRuntime`：`Metal4DisplayRuntime` 三者皆實作，`VSRuntime` 只實作 `FrameRuntime`（見[模組一覽](modules.md#模組一覽)）。

```swift
// FlowModuleAPI
/// 只提供身分；id 唯一，重複註冊拋 RegistrationError.duplicate
public protocol NodeRuntime: AnyObject, Sendable {
    var id: RuntimeID { get }
}

/// 接受，或拒絕的英文原因（log 與 `PlayerError.detail`）
public enum Acceptance { case accepted, rejected(reason: String) }

/// 能執行 Display Graph 並提供內建步驟
public protocol DisplayRuntime: NodeRuntime {
    /// 能直接取樣（zero-copy）的幀排列；核心交給影片解碼器協商（見解碼策略）
    var acceptedPixelFormats: Set<VideoPixelFormat> { get }
    /// 實作的內建步驟（DisplayStep.Kind 每個內建步驟一種）；FlowGraph 只在其中編譯
    var supportedSteps: Set<DisplayStep.Kind> { get }
    /// render 返回後 pipeline 仍持有的幀數上限（GPU 未完成）；核心計入幀數預算
    var maxFramesInFlight: Int { get }
    /// 控制平面；能否畫進 presenter
    func accepts(_ presenter: any Presenter) -> Acceptance
    /// 控制平面，每次配對一次；結果持有畫進 presenter 所需的資源
    func connect(_ presenter: any Presenter) throws -> any DisplayConnection
    /// 控制平面，不得阻塞；makePipeline 是否不必建立昂貴狀態（pipeline state）。預設 true
    func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool
    /// 背景（非 main actor、非 Render 執行緒）；建立並保留 makePipeline 需要的昂貴狀態，失敗留給 makePipeline 拋出。預設不做事
    func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async
}

/// 能執行 Frame Graph 段（見 Frame Graph）
public protocol FrameRuntime: NodeRuntime {
    /// main actor 以外的任何執行緒，同 NodeType.make；這些節點組成的段對輸入的需求
    func requirements(for nodes: [any RenderNode]) -> SegmentRequirements
    /// 背景，可阻塞；把連續同 runtime 的節點編成一段，經 input 向上游要幀，輸出至多同時持有 maxHeldFrames 幀；
    /// 逾時的呼叫被放棄、返回後釋放，可能同時呼叫
    func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource
}

public struct SegmentRequirements: Sendable, Equatable {
    public var pixelFormats: [VideoPixelFormat]  // 接受的輸入排列，依偏好；含 runtime 自己能轉換的
    public var heldInputFrames: Int              // 段內持有的輸入幀（時間窗、執行緒），同解碼器的 outputDelay
}

/// 模組的影像處理節點；runtime 轉型為自己的節點協定
public protocol RenderNode: AnyObject, Sendable {
    var descriptor: NodeDescriptor { get }   // id、placement（.frame 或 .display(hook)）、是否逐像素、是否 sampler、需求色彩空間、品質層級數、讀的 Property、綁定與存下的紋理
    var runtime: RuntimeID { get }           // 由哪個 runtime 執行
    /// 品質層級（0 最高）；各層級的 NodeSpec 相同，由 runtime 在兩幀之間呼叫，不重新編譯
    func setQuality(_ level: Int)
}
/// Display Graph 節點：由 runtime 同步編碼 GPU 指令、不得阻塞；獨占一個 pass，sampler（`NodeDescriptor.isSampler`）除外
public protocol ShaderNode: RenderNode {
    /// 控制平面，每次編譯；回傳輸出規格與 pass 內用的 scratch 紋理（供 FlowGraph 規劃紋理），及此 plan 的狀態；拋錯則此 plan 略過該節點
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures
}
/// Frame Graph 節點：可非同步、用 CPU 或外部 runtime；只能放 Frame Graph，輸出與需要的前後幀由段決定
public protocol FilterNode: RenderNode {}

public enum NodePlacement: Sendable, Equatable {
    case frame                               // Frame Graph，依使用者順序；runtime 為 FrameRuntime
    case display(Hook)                       // Display Graph，掛在 hook
}

public struct NodeSpec: Sendable, Equatable {
    public var texture: TextureSpec          // 尺寸與格式（TextureFormat）
    /// 取樣點相對來源的 offset（正規化，對應 mpv `NAME_off`），由縮放器補償
    public var transform: TextureTransform
}

public struct NodeTextures: Sendable, Equatable {
    public var output: NodeSpec
    public var scratch: [ScratchTexture]     // 只在節點的 pass 內存活（見紋理表）；sampler 沒有
    public var state: (any NodeState)?       // 此 plan 的 encode 讀的值（見 Hook Points 的參數）；NodeState 為 AnyObject & Sendable
}

public struct ScratchTexture: Sendable, Equatable {
    public var size: PixelSize
    public var format: TextureFormat
}

/// 節點與 plan 的紋理；drawable 另為 DisplayPixelFormat
public enum TextureFormat: String {
    case r16Float, rg16Float, rgba16Float, r32Float, rg32Float, rgba32Float
}

/// runtime 與一個 presenter 的配對；核心在其所有 pipeline 之後、於控制平面釋放
public protocol DisplayConnection: AnyObject {
    /// 控制平面；plan 的 `NodePass` 與 sampler 的 fetch 執行 nodes 中對應的節點，encode 時帶 states 中同索引的 NodeTextures.state，pipeline 持有到 GPU 用完其幀；
    /// plan 或狀態改變就重新呼叫，昂貴狀態（pipeline state）由 runtime 快取，已準備的 plan 不再建立
    func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode], states: [(any NodeState)?]) throws -> any DisplayPipeline
    /// 控制平面，此 connection 的 pipeline 全部釋放後（最後一個媒體卸載）；期間不建立 pipeline。釋放繪製所持有的幀、解碼 surface 的紋理與留給之後 pipeline 的記憶體，可短暫等 GPU
    func releaseIdleResources()
    /// 任何執行緒；此 connection 所有 pipeline 的提交、pass 數與 GPU 時間
    var statistics: DisplayCounters { get }
    /// 任何執行緒，讀取不使 runtime 多量（不同於 statistics）；最後建立的 pipeline 為 plan 所建時，其各 pass 的 GPU 時間，否則為空。預設為空
    func passTimes(for plan: DisplayPlan) -> [DisplayPassTime]
}

public struct DisplayPassTime: Sendable, Equatable {
    public static let recentFrames = 8
    public var frames: UInt64                // 量到的幀數
    public var time: UInt64                  // 合計奈秒
    public var recentMinimum: UInt64         // 最近 recentFrames 個量到的幀中最短的；不足時為 0
}

public protocol DisplayPipeline: AnyObject {
    /// Render 執行緒，每 vsync 最多一次；不得阻塞。幀、overlay 與 plan 都沒變時核心不呼叫，畫面維持上一個 drawable
    /// vsync 帶顯示時間與當前 EDR headroom（`VSyncTiming`）；只畫進符合 plan 輸出的 drawable
    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult
}

/// committed：已提交；deferred：這次沒畫（沒有 drawable、GPU 忙、drawable 不符 plan），核心下個 vsync 再畫；
/// rejected：這個 pipeline 畫不了這一幀（如格式不同），不再重試
public enum RenderResult { case committed, deferred, rejected }
```

|      | `FlowGraph`（核心）                                      | `DisplayRuntime`（模組）                              |
| ---- | -------------------------------------------------------- | ----------------------------------------------------- |
| 拓撲 | 依固定順序排列內建步驟、依 hook 排入節點、切分 pass      | —                                                     |
| 規格 | 解析色彩、套用幾何、計算 letterbox、呼叫 `configure`     | —                                                     |
| 資源 | 規劃[紋理表](#紋理表)、估算成本（`DisplayCost`）          | 紋理快取、uniform ring、residency set、多 pass 的 heap 與 uniforms（每個 connection 一份，pipeline 間重用）；暫存紋理的 aliasing（每個 pipeline 一份） |
| 執行 | —                                                        | 合併 pass、編碼與提交、pipeline cache、GPU 計時        |

presenter 與 runtime 由核心成對選擇（[ADR 22](../architecture.md#架構決策)）：

- **配對**：`DisplayOutput.attach` 依序以 `PresenterFactory` 建立 presenter，交給第一個 `accepts` 它的 runtime `connect`；`connect` 失敗換下一個接受的 runtime，沒有 runtime 接受時換下一個 factory，全部失敗才丟 `allCandidatesFailed`，列出各 factory 的錯誤與各 runtime 拒絕的原因。
- **載入**：建立 pipeline 前由 `DisplayOutput.prepare` 決定這一對，影片解碼器依該 runtime 的 `acceptedPixelFormats` 協商排列（見[解碼策略](engine.md#解碼策略)）；沒有 attach 時不解碼影像。此時配對會選的 presenter factory 與使用中的不同時（模組停用，或偏好的模組啟用；對此 surface 失敗過的略過），以保留的 surface 重新建立 presenter 並配對；只有 runtime 不同時，以同一 presenter 重新配對；失敗時 `load` 以 `displayFailed` 失敗。播放中的改選同樣經 `prepare`（見[啟用與停用](modules.md#啟用與停用)）。載入中 attach 的新 surface 從下一次載入起使用。
- **分工**：presenter 只提供每個 vsync 的 destination（drawable）、套用 `DisplayPlan.Output` 並回報顯示時間；畫進它的 GPU 資源由 `DisplayConnection` 持有。runtime 取用 presenter 的具體介面（如 `FlowMetal` 的 `MetalPresenter`）屬模組內部。
- **內建步驟**：`FlowGraph` 只以 `supportedSteps` 中的步驟編譯，`Metal4DisplayRuntime` 宣告全部。必要的為 `chromaUpsample`、`yuvToRGB` 與 bilinear `scale`：plan 需要而缺少時拒絕（`DisplayGraphError.unsupportedStep`，與輸出尺寸無關，尚未有尺寸時亦然；載入以 `displayFailed` 失敗並附原因）。缺少選用的步驟時：
    - `colorAdjust`、`dither`：略過，同不調整、不 dither。
    - 縮放光域：缺少該光域的任一步驟（`linearize`、`sigmoidize`、`unsigmoidize`、`delinearize`）時為 gamma。
    - Graph tone mapping：缺少 `linearize`、`toneMap` 或 `encode` 時改由 compositor，compositor 也不能時拒絕 plan。
    - `overlay`：同沒有字幕 renderer，不啟用字幕（見[字幕的選擇](subtitles.md#契約)）。播放中改配沒有它的 runtime 時字幕關閉並寫入 `sub.track`；再改配有它的 runtime 後，同重新啟用的 renderer，再次選擇字幕軌才恢復（見[啟用與停用](modules.md#啟用與停用)）。
    - 因此沒有到達的 hook（`linear`、`sigmoid`、`tonemap`）上的節點不綁定，原因列在 `PlayerStatistics.nodes`。
- **準備**：plan 需要的 pipeline state 尚未編譯時（`isPipelinePrepared` 為 false），核心不在控制平面呼叫 `makePipeline`，先在背景 `preparePipeline`，期間舊 pipeline 照常繪製（見[編譯](#編譯)）。
- **統計**：runtime 在 Render 執行緒與 GPU 完成的 callback 以原子計數器記錄，不上鎖、不配置；核心只在 `PlayerAPI.statistics` 被讀取時於控制平面讀 `statistics`（見[統計](player-api.md#統計)）。各 pass 的耗時另由 `passTimes(for:)` 回報，核心依 plan 對到節點（列在 `PlayerStatistics.nodes`），並據以逾時 bypass（見[編譯](#編譯)）。
- **節點**：`NodePass` 與 sampler 的 fetch（`FusedPass.Fetch.sampler`）以 `DisplayStep.Node` 的索引指向 `makePipeline` 的 `nodes`，由 `FlowGraph` 依 hook 排入（見 [Hook Points](#hook-points)）。具體編碼介面屬 runtime 模組：`FlowMetal` 定義 `Metal4ShaderNode: ShaderNode` 與 `Metal4SamplerNode: ShaderNode`，runtime 以 `as?` 取得自己的節點型別（見 [DisplayRuntime](#displayruntime)）。
- **影像**：`ImageRuntime`（`makeImageRenderer()`）把單一幀依 `DisplayPlan` 畫進新的影像，不經 presenter，供[縮圖](engine.md#縮圖)；同樣宣告 `acceptedPixelFormats`；`Metal4DisplayRuntime` 兩者皆實作。
- **釋放**：pipeline 可強參照 connection。核心在 Render 執行緒釋放 pipeline（換新，或 `RenderLoop.detach`），之後才由 `DisplayBinding`、`DisplayOutput` 在控制平面釋放 connection，所以等 GPU 只發生在控制平面。connection 跨載入沿用：經它繪製的最後一個 `DisplayBinding` 解除（停止、換片、失敗）後，核心在控制平面呼叫 `releaseIdleResources`，讓上一部片的 surface 不必等到下一次繪製才釋放；換 pipeline（視窗縮放、調整色彩）不呼叫，紋理照常重用。

#### Plan 不變式

`FlowGraph` 編譯的每個 plan 都滿足下列條件，runtime 依此執行、不檢查；`makePipeline` 與 `ImageRenderer.render` 只為自己不能執行的 plan 拋錯（見[編譯](#編譯)）。`FlowGraphTests` 的 `PlanInvariants` 逐條對 golden 與各種輸入組合驗證：

- **pass**：至少一個；恰有一個 fused pass 的 fetch 為 `source` 或 `sourceTextures`，之前只有 plane hook 的節點與合併平面的 `planes` pass，之後只有節點的綁定讀解碼的平面；最後一個寫 target，其餘寫紋理。
- **紋理表**：即 pass 寫出的紋理，名稱唯一、不含 `OUTPUT` 與解碼平面的 `PLANE0`～`PLANE2`，每張只寫一次；pass 讀的紋理（含 `FusedPass.SourcePlanes` 與節點的綁定）由之前的 pass 寫出，或為解碼的平面（重繪的 pass 另讀 `OUTPUT`）。
- **`writesOutput`**：有 `overlay` 且不只一個 pass 時才為 true。
- **節點**：`DisplayStep.Node.index` 指向 `makePipeline` 的 `nodes`，`id`、`isSampler`、`readsInput` 與該節點一致；`NodePass` 不是 sampler，sampler 只做 fetch。
- **來源步驟**：讀解碼的平面時，`chromaUpsample` 只在 4:2:0、4:2:2 且必有；有紋理取代平面時（`sourceTextures` 與合併的 `planes`），只在 chroma 與 luma（或合併所寫）尺寸不同時有；取樣比例皆等於來源；`yuvToRGB.bitDepth` 等於來源，matrix 為 identity 時來源為 4:4:4 或 GBR、沒有紋理取代平面，GBR 來源的 matrix 必為 identity；`colorAdjust` 的轉移函數為來源的，`gamma` > 0。
- **光域**：每個光域步驟接在前一步留下的光之後，跨 pass 亦然（節點不改變光域）：`linearize` 由來源的訊號到顯示線性光，`sigmoidize` 由線性到 sigmoid，`unsigmoidize` 反之（參數與其前的 `sigmoidize` 相同），`delinearize` 由線性回到訊號，`toneMap` 在線性光，`encode` 由線性到輸出；`linearize`、`delinearize` 的轉移函數為來源的。所以同一 pass 不會有反方向的步驟。`overlay` 與 target 收到的是來源的訊號，或已 `encode` 的畫面；PQ／HLG 來源而 compositor 不 tone map 時為後者。
- **輸出**：`OutputColor.isValid`；輸出的 primaries 有 `chromaticities`；`encode` 由有 `chromaticities` 的 primaries 轉到輸出的 primaries，曲線為輸出的轉移函數；`overlay` 至多一個，primaries 為輸出的，曲線為輸出的 PQ、HLG 或 linear，其餘為 sRGB。
- **dither**：只在寫 target 的 pass，`bitDepth` 為 drawable 的位元深度（浮點 drawable 不 dither）。
- **tone mapping**：`toneMap.sourcePeak` 在 203～10000 nits；`targetPeak` 為 `nil` 若且唯若 `DisplayPlan.followsHeadroom`，否則大於 0。

### 內建步驟

步驟依 hook 順序列出；同一 pass 內依 `FusedPass` 的欄位執行（見 [Pass 切分](#pass-切分)）。

```mermaid
flowchart LR
    L[("plane 0（Y'）")] --> Y2R
    C[("plane 1（CbCr）")] --> CU
    CU["chromaUpsample<br/>bilinear<br/>size = source"] --> Y2R["yuvToRGB<br/>matrix · range · bitDepth<br/>size = source"]
    Y2R --> CA["colorAdjust（有調整時）<br/>size = source"]
    CA --> LI["linearize → sigmoidize<br/>（scale 節點縮放時，依 render.scale-light）<br/>size = source"]
    LI --> SC["scale<br/>bilinear 或 scale 節點<br/>size = output"]
    SC --> UN["unsigmoidize → delinearize<br/>（與 linearize 成對）<br/>size = output"]
    UN --> TM["linearize → toneMap → encode<br/>（Graph tone mapping 時）<br/>size = output"]
    TM --> OV["overlay（接上 overlay 佇列時）<br/>size = output"]
    OV --> DI["dither（drawable 精度較低時）<br/>size = output"]
    DI --> T[("target")]
```

- **chroma 升取樣**：bilinear；luma 不經此步。4:4:4 與單平面 luma 時省略。位置依 `ColorInfo.chromaLocation`，未指定時為 left（co-sited）；H.273 只對 4:2:0 定義，4:2:2 只取水平部分（H.264／HEVC 的 4:2:2 即 co-sited）。`VideoPixelFormat` 以屬性描述排列（平面配置、色度取樣、位元深度、樣本對齊、色彩模型），皆不含 alpha，`DisplayGraph`、`SurfaceTextureCache`、`DisplayProgram` 只讀屬性，不依名稱分支；名稱只供 plan 與統計顯示。排列為雙平面 Y'CbCr：4:2:0（`nv12`、`p010`）、4:2:2（`nv16`、`p210`）、4:4:4（`nv24`、`p410`）；三平面 Y'CbCr（Cb、Cr 各一個平面，即 FFmpeg 的 `yuv420p`、`yuv422p`、`yuv444p`、`yuv420p10`、`yuv422p10`、`yuv444p10`）；16-bit 的雙平面 4:2:2、4:4:4（`p216`、`p416`，即 CoreVideo 的 `sv22`、`sv44`，ProRes 的原生輸出；只有 video range 的型別，range 仍依 `ColorInfo`）；三平面的 12-bit（`yuv420p12`、`yuv422p12`、`yuv444p12`）；與單色的單平面 luma（`gray`、`gray10`，即 CoreVideo 的 `L008`、`L010`，不分 range；低位對齊的 `gray10le`、`gray12le`，沿用 FFmpeg 的名稱）；色彩模型為 RGB 的三平面 GBR（`gbrp`、`gbrp10`、`gbrp12`，即 FFmpeg 的 `gbrp`、`gbrp10le`、`gbrp12le`），G、B、R 依序放在 Y'、Cb、Cr 的平面、皆不降取樣，`yuvToRGB` 一律以 identity 讀取；雙平面與 `gray10` 的 10-bit 放在 16-bit 樣本的高位，三平面、`gray10le`、`gray12le` 的 10／12-bit 在低位（同 FFmpeg 的 `yuv420p10le`），16-bit 填滿樣本（10-bit 的 ProRes 422 亦以 16-bit 的 code 表示），code scale 由位元深度與對齊推得。CoreVideo 沒有的排列（4:2:2、4:4:4、10／12-bit 的三平面、GBR 與低位對齊的單色）以 Flow 自訂的型別（如 `Fy22`、`Fx20`、`Fg44`、`Fx00`，不分 range）在第一次取用時向 CoreVideo 登記平面描述，pool 與 `CVPixelBufferGetPlaneCount` 等因此與系統型別相同；`yuv420p` 即 `y420`／`f420`。單平面 luma 沒有 chroma texture，pass 只讀 plane 0，kernel 以中性色度代入。
- **YUV→RGB**：依 `ColorInfo` 的 matrix、range 與位元深度 dequantize 並轉成非線性 RGB。`yuvToRGB` 的 matrix 為契約的 `DisplayStep.YUVMatrix`：BT.601（`smpte170m`）、BT.709、BT.2020 NCL 與 identity，其餘由 `DisplayGraph` 近似：BT.470BG、FCC 為 BT.601；BT.2020 CL、ICtCp 為 BT.2020 NCL；SMPTE 240M、YCgCo、SMPTE 2085、chroma-derived 為 BT.709。identity 即 R'G'B'：G、B、R 放在 Y'、Cb、Cr 的樣本（H.273），不轉換，三者皆依 luma 的 range dequantize；GBR 排列一律為 identity，H.273 只容許 4:4:4，故其他 Y'CbCr 排列標示 identity 時視為 BT.709。
- **色彩調整**：Property `video.brightness`、`video.contrast`、`video.saturation`、`video.gamma`（整數 −100～100，0 為不調整）在 `yuvToRGB` 後加逐像素的 `colorAdjust`（即 `main` hook 之前，同 libplacebo），併入同一 pass；全部為 0 時省略，plan 與未調整時相同。語意同 mpv，依序：彩度 `1 + saturation/100` 倍（R'G'B' 以 matrix 的 luma 為中心縮放，等同縮放 CbCr）、對比 `1 + contrast/100` 倍（以黑為支點）、亮度加 `brightness/100`、gamma `x^(1/γ)`，`γ = 8^(gamma/100)`。gamma 之前小於 10⁻⁶ 的值視為 0，否則 dequantize 留下的誤差會被 `x^(1/8)` 放大成可見的灰。
    - **光域**：SDR 直接作用於來源的非線性 R'G'B'。PQ／HLG 的參考白在編碼值約 0.58／0.75，直接套用會使同一調整在 HDR 強數倍、gamma 支點落在錯誤亮度；故先轉為以 SDR 參考白（203 nits，BT.2408）為 1 的顯示光（HLG 以 1000 nits 的 OOTF，同 `toneMap`），以 1/2.4 次方編碼後套用，再轉回來源轉移函數。參考白以下與 SDR 影片效果一致，高光等比縮放，gamma 以參考白為支點；不 clamp 到 1，超出的部分由 drawable 與 compositor tone mapping 處理（見[輸出色彩](#輸出色彩)）。
    - **縮圖不套用**：縮圖是預覽位置用的關鍵幀，調整時不必重畫或清快取。
- **輸出**：kernel 寫非線性 RGB，保留來源的色域與轉移函數，由系統 compositor 轉換（見[輸出色彩](#輸出色彩)）；Graph tone mapping 時另經 `encode`（見下）。
- **Tone mapping**：PQ／HLG 只由 compositor 或 Graph 其中一方 tone map，依 Property `render.tonemap` 與輸出能力（路徑見[輸出色彩](#輸出色彩)）。Graph tone mapping 時 `scaled` 之後為顯示線性光（同縮放光域，1 為 203 nits）：縮放光域為 gamma 時在此加 `linearize`，否則不加 `delinearize`；接著 `tonemap` hook 的節點或內建的 `toneMap`，再加 `encode`。內建的步驟皆為逐像素、併入當前 pass；`tonemap` 節點獨占一個 pass，`encode` 在其後的 pass。
    - **`toneMap`**：BT.2390 EETF 作用於 max(R,G,B)（保持色相），把來源峰值對應到目標峰值。來源峰值依序取 MaxCLL、mastering 最大亮度、1000 nits（HLG 一律 1000），有色彩調整時再經 `ColorAdjust.peak(after:)`，限於 203～10000。目標峰值為 SDR 白，或為 `nil`：runtime 每幀以 `VSyncTiming.headroom` × 203 nits 為 uniform，不重新編譯；headroom 足以顯示來源峰值時照原值。
    - **`encode`**：線性光下由來源 primaries（沒有 `chromaticities` 者依[輸出色彩](#輸出色彩)近似）轉到輸出的 primaries，再依 `Encoding.curve` 以 sRGB 曲線或 extended linear 編碼；extended linear 不 clamp，Display P3 之外的 BT.2020 色以負值保留。
    - **`render.tonemap`**：`auto`（預設）在 compositor 能 tone map 來源時為 `system`，否則由 Graph 以偏好順序中第一個綁定的 `tonemap` 節點、沒有時以 `toneMap`；`system` 為 compositor，不產生步驟，不能時同 `bt2390`；`bt2390` 為 `toneMap`；其他值為該 id 的節點，不存在或綁定失敗時為 `toneMap`。唯讀的 `render.tonemappers` 依偏好順序列出 `tonemap` 節點 id。實際的路徑（`system`、`bt2390` 或節點 id）記在統計的 `toneMapper`。
    - **降級**：節點綁定失敗或 runtime 拒絕含節點的 plan 時改用 `toneMap`。路徑只依 Property 與輸出能力決定，不因失敗在播放中切換 compositor 與 Graph，避免亮度跳動。
- **Overlay**：接上 overlay 佇列時（`DisplayGraphInput.overlay`；載入時有字幕軌即在第一個 plan，切換字幕軌時經 `DisplayBinding.setOverlays`），最後加逐像素的 `overlay`，併入最後一個 pass；沒有時 plan 與 Minimal 完全相同。runtime 把 `render` 收到的 `OverlayFrame` 畫到 `rect`（`OverlayFrame.target.size` 與 drawable 不同時，等比縮放並置中），蓋過影片與黑邊；沒有 overlay 的幀照常畫影片。overlay 是 premultiplied sRGB，在輸出的編碼下 blend；寫定點 drawable 的 pass 混合在 clamp 到 [0, 1] 的畫面上（drawable 本來就會 clamp，結果因此與 pass 數無關，同 mpv 把 OSD 畫在已 clamp 的畫面上）；同 `encode`，轉換由 `DisplayGraph` 編進步驟：`Overlay.primaries` 為輸出的 primaries，`Overlay.curve`（`OverlayCurve`）為 sRGB、輸出的 PQ／HLG 或 linear，runtime 依此轉換、不讀 `DisplayPlan.Output`：
    - **SDR**：線性光下由 BT.709 primaries 轉到輸出的 primaries，再以 sRGB 曲線編碼；BT.709 輸出等於原值。
    - **PQ／HLG**：白色為 `Overlay.hdrWhite`（203 nits，BT.2408 的 SDR 參考白），轉 BT.2020 等輸出 primaries 後以 PQ 或 HLG（1000 nits 的 OOTF，同 `toneMap`）編碼，不因影片亮度刺眼；字幕模組不需知道 HDR。
    - **Extended linear**：白為 1（即 `Overlay.hdrWhite`），轉到 Display P3 後不編碼。
- **Dither**：最後加逐像素的 `dither`（`DisplayStep.Dither`），併入最後一個 pass、接在 overlay 之後：runtime 加上 8×8 Bayer 門檻（ordered dither，小於 drawable 的一階），再由 drawable 捨入，漸層不出現色帶。浮點 drawable（`rgba16Float`）不加。依 Property `render.dither`：
    - **`auto`**（預設）：畫面精度高於 drawable 時才加：來源位元深度高於 drawable，或有 Minimal 以外的步驟（色彩調整、光域、tone mapping、節點等以 shader 精度計算，不再落在整數 code 上）；Minimal 的 plan 不變。偏好順序中第一個綁定的 `dither` 節點取代內建 dither；沒有節點時不為內建 dither 多加 pass，最後一步是節點（自行寫 target）時不加。
    - **`no`**：不加。**`ordered`**：任何定點 drawable 皆加內建 dither（含 Minimal）。其他值為該 id 的 `dither` 節點，不存在或綁定失敗時為內建 dither。唯讀的 `render.ditherers` 依偏好順序列出 `dither` 節點 id。
    - **縮圖不套用**：縮圖尺寸小，8-bit 足夠。
    - **成本**：每像素數個整數運算與一次加法，併入既有 pass，不增加 pass 與讀寫。
- **縮放光域**：`scale` 節點（見 [Hook Points](#hook-points)）縮放時，依 Property `render.scale-light` 在 `main` 之後加 `linearize`（與 `sigmoidize`），在 `scale` 之後加 `unsigmoidize`、在 `scaled` 之後加 `delinearize` 轉回來源的轉移函數（Graph tone mapping 時不加），皆為逐像素；光是顯示線性，1 為 SDR 參考白（203 nits，BT.2408）：SDR 以 BT.1886（黑為 0，即 2.4 次方），PQ、HLG 同色彩調整的轉換（HLG 以 1000 nits 的 OOTF），縮放器下衝的負值為黑。sigmoid 同 mpv（中心 0.75、斜率 6.5，作用於 clamp 到 [0, 1] 的光），避免暗邊的振鈴。
    - **`auto`**（預設）：同 mpv，升頻 sigmoid、降頻（任一軸縮小）線性；PQ、HLG 一律 gamma（同 libplacebo：極端亮度差在線性光放大振鈴，sigmoid 只能表示 [0, 1]），明確選 `sigmoid` 時改為線性。
    - **gamma**：不加步驟，縮放器作用於來源的轉移函數。沒有 `scale` 節點綁定或不需縮放（1:1）時一律 gamma，bilinear 照舊併入第一個 pass，plan 與 Minimal 相同。
- **幾何**：`scale` 依 `VideoFormat.geometry`（編譯進 `DisplayPlan.geometry`）與 Property `video.rotate` 套用旋轉、鏡像與像素長寬比，並等比縮放置中於輸出（letterbox）；之前的步驟皆處理未旋轉的儲存畫面（同 mpv）。算法見[縮放](#縮放)。

### 輸出色彩

`DisplayGraph` 依來源色彩、`DisplayTarget.headroom` 與輸出能力（presenter 以 `DisplayTarget.capability` 宣告，縮圖固定 `OutputCapability.sdr`）決定 `DisplayPlan.Output` 的 drawable 格式與 `OutputColor`；presenter 只套用，不讀來源。輸出能力 `OutputCapability` 列出 presenter 能交給 compositor 的色彩空間（primaries 與轉移函數）、drawable 格式，以及 compositor 是否 tone map PQ／HLG。下表為 `MetalLayerPresenter`（`OutputCapability.compositor`）；HDR 的 tone mapping 由誰做見[內建步驟](#內建步驟)的 `render.tonemap`：

| 來源 | tone mapping | `headroom` | drawable | 色彩 | `dynamicRange` | `toneMapping` |
| --- | --- | --- | --- | --- | --- | --- |
| SDR 8-bit | — | — | `bgra8Unorm` | 來源 | `standard` | `none` |
| SDR 10-bit | — | — | `bgr10a2Unorm` | 來源 | `standard` | `none` |
| HDR（PQ／HLG） | compositor | 1（SDR 螢幕） | `rgb10a2Unorm` | 來源 | `standard` | `compositor` |
| HDR（PQ／HLG） | compositor | > 1 | `rgb10a2Unorm` | 來源 | `extended` | `compositor` |
| HDR（PQ／HLG） | Graph | 1 | `bgr10a2Unorm` | 來源 primaries、sRGB | `standard` | `none` |
| HDR（PQ／HLG） | Graph | > 1 | `rgba16Float` | extended linear Display P3 | `extended` | `none` |

`OutputCapability.sdr` 只有 SDR 色彩空間與 `bgra8Unorm`、不 tone map，所以一律為 `bgra8Unorm`、`standard`、`none`：縮圖尺寸下 8-bit 足夠，且任何顯示端都能顯示。SDR 來源沿用其色彩；HDR 來源由 Graph tone mapping 到 SDR 白，保留 primaries、轉移函數為 sRGB，由 compositor 轉色域。

- **Graph tone mapping 到 headroom**：輸出能力含 `rgba16Float` 與 `OutputColorSpace.extendedLinearP3`（`showsExtendedLinear`）且 `headroom` > 1 時，drawable 為 extended linear Display P3，1 為 SDR 白（EDR 的原生格式），`toneMap` 的目標為當前 headroom；否則 tone mapping 到 SDR 白。`DisplayPlan.followsHeadroom` 表示畫面依當前 headroom：當前 headroom 改變時 `RenderLoop` 重畫（暫停時亦然，presenter 經 `displayTargetDidChange` 通知），不重新編譯。

- **色域與轉移函數**：沿用來源的 primaries 與 transfer，由 compositor 轉到螢幕色域，不多一個 pass。presenter 只標記輸出能力中的組合（`OutputCapability.colorSpaces`；`OutputColorSpace.standard` 為下表，其 primaries 皆有 `ColorPrimaries.chromaticities`），其餘由 `DisplayGraph` 近似（見下）。drawable 格式依位元深度選輸出能力中的 10-bit 格式（見下），否則 `bgra8Unorm`。
- **Tone mapping**：只由一方做，`ToneMapping` 表示 presenter 對 compositor 的要求。`compositor`：compositor 依靜態 HDR metadata 對應到當前 headroom，並跟隨參考模式與省電狀態；只用於 PQ／HLG。`none`：訊號已在範圍內（SDR，或由 Graph 對應），compositor 不得再做。`OutputColor.isValid` 檢查兩者與轉移函數一致。
- **10-bit 格式**：compositor tone mapping 時用 `rgb10a2Unorm`，其餘用 `bgr10a2Unorm`；輸出能力只有其一時用該格式。compute 寫入的 drawable 沒有無損壓縮（見 [DisplayRuntime](#displayruntime)），compositor 對未壓縮的 `bgr10a2Unorm` 做 tone mapping 時另走昂貴路徑：4K HDR10 60p 於 1280×720 pt 視窗，WindowServer GPU 約 15% → 5%，記憶體不變（M4 Max）。不 tone map 時兩者在視窗中的合成成本相同，但全螢幕時只有 `bgr10a2Unorm`（顯示硬體的 ARGB2101010）由顯示硬體直接疊合，`rgb10a2Unorm` 仍由 WindowServer 以 GPU 合成（1080p24 約 2%）；HDR10 的 `rgb10a2Unorm` 全螢幕時 WindowServer 亦幾乎不用 GPU（見[合成](../benchmark.md#合成)）。
- **EDR**：只在 HDR 來源且螢幕有 headroom 時開啟，因為 EDR 耗電。`headroom` 是螢幕可達的上限，不隨亮度變動；隨亮度變動的當前 headroom 只在 `VSyncTiming.headroom`。plan 只記 `dynamicRange`，所以在 EDR 螢幕間移動時 plan 不變、不重建 pipeline。
- **HDR metadata**：描述 drawable，不是來源。來源為 `VideoFormat.hdr`（mastering display、MaxCLL／MaxFALL）：`FlowFFmpeg` 先讀容器（MP4 `mdcv`／`clli`、Matroska），再讀 HEVC hvcC 內的 SEI。PQ 有色彩調整時，MaxCLL 改為來源峰值（同 `toneMap`）經 `ColorAdjust.peak(after:)` 的上限（至少 203 nits，overlay 的白），MaxFALL 改為未知；HLG 不帶靜態 metadata。
- **compositor 的對應**：只依 mastering 最大亮度，沒有時同 1000 nits；不讀 MaxCLL，故 MaxCLL 只保持 metadata 正確、不改變畫面。超過 mastering 峰值的高光漸壓、不硬切；mastering 峰值高於螢幕可顯示時整體壓暗。`none` 與不帶 metadata 相同，照原值顯示（macOS 26、M4 Max XDR，headroom 16，ScreenCaptureKit HDR 擷取實測）。
- **套用**：核心在新 plan 的 pipeline 建好後呼叫 `Presenter.apply(plan.output)`；`apply` 在 main actor；`MetalLayerPresenter` 設 `CAMetalLayer` 的 `drawableSize`（見[視窗大小影響縮放的路線](#視窗大小影響縮放的路線)）、`colorspace`（如 `itur_2100_PQ`）、`pixelFormat`、`EDRMetadata`（HDR10 或 HLG）、`toneMapMode`（`compositor` 為 `automatic`，`none` 為 `never`）與 `wantsExtendedDynamicRangeContent`，`followsHeadroom` 時另以 `contentsHeadroom` 標記當前 headroom（其餘為 0，不標記）；`OffscreenPresenter` 只套用 drawable 格式，在此建好新格式的目標，Render 執行緒只換用、不配置。

`OutputColorSpace.standard`（CoreGraphics、CoreVideo 有名稱的組合）：

| primaries | transfer |
| --- | --- |
| BT.709、BT.2020、Display P3（`smpte432`） | BT.709、sRGB、PQ、HLG |
| SMPTE C（`smpte170m`）、BT.470BG | BT.709 |

其餘由 `DisplayGraph` 近似到輸出能力中最接近的組合：先依下列固定的近似表，不在輸出能力中時改用 BT.709 primaries（HDR 保留轉移函數；SDR 改 BT.709 曲線），再不在時取輸出能力中第一個同為 SDR 或 HDR 的組合。近似表對 `OutputCapability.compositor` 的結果以 golden 鎖定（`Packages/Core/Tests/Kernel/FlowGraphTests/Golden/color-approximation.json`）；`LayerFormat` 只為 `OutputCapability.compositor` 的組合各對應一個色彩空間，以測試對齊：

- **transfer**：BT.601、BT.2020 與 BT.709 曲線相同；PQ、HLG、sRGB 以外一律為 BT.709。
- **primaries**：DCI-P3 為 Display P3；SMPTE 240M、BT.470M 為 SMPTE C；EBU 3213 為 BT.470BG；film、SMPTE 428 為 BT.709。
- **組合**：SMPTE C、BT.470BG 搭 PQ／HLG 時 primaries 改為 BT.709，搭 sRGB 時 transfer 改為 BT.709。

### Hook Points

模組以 `context.components` 註冊節點，placement 為 `.display(hook)`；`FlowGraph` 編譯時由 `StepBuilder` 依 hook 順序列出內建步驟，在畫面到達的 hook 放標記（只在會命名畫面的 hook，見[紋理表](#紋理表)的命名），並接上 `NodeScheduler` 在該 hook 綁定的節點；順序對齊 mpv（`Hook` 依序為 `plane`、`plane-scaled`（各依 `VideoPlane` 的順序）、`native`、`main`、`linear`、`sigmoid`、`preKernel`、`scale`、`postKernel`、`scaled`、`tonemap`、`output`、`overlay`、`dither`；統計與 log 中寫作 `plane(luma)`、`plane-scaled(chroma)`、`pre-kernel`、`main`）：

| Hook | 位置 | 節點讀的紋理 |
| --- | --- | --- |
| `plane(luma)` | 最前，讀解碼的平面 | 解碼的 Y' 平面（`PLANE0`）；輸出為 `LUMA` |
| `plane(chroma)` | `plane(luma)` 之後 | 解碼的 CbCr 平面（`PLANE1`）；三平面的 Cb、Cr 先合併成一張 `CHROMA`（同 mpv）；輸出為 `CHROMA` |
| `plane-scaled(chroma)` | chroma 升取樣到 luma 尺寸之後 | `CHROMA_SCALED`：Cb、Cr，luma 尺寸 |
| `native` | 平面合併之後、`yuvToRGB` 之前 | `NATIVE`：Y'CbCr，luma 尺寸 |
| `main` | `yuvToRGB`、`colorAdjust` 之後 | `MAIN`：非線性 R'G'B'，來源尺寸（或前一個節點的輸出） |
| `linear` | `linearize` 之後；縮放光域為 linear 或 sigmoid 時 | `LINEAR`：顯示線性 RGB |
| `sigmoid` | `sigmoidize` 之後；縮放光域為 sigmoid 時 | `SIGMOID` |
| `pre-kernel` | 縮放之前，`linear`、`sigmoid` 之後（mpv `PREKERNEL`） | 依縮放光域為 `MAIN`、`LINEAR` 或 `SIGMOID`；可以 `PREKERNEL` 綁定 |
| `scale`（單選） | 取代 bilinear 縮放 | `MAIN`、`LINEAR` 或 `SIGMOID`（依縮放光域）；輸出 `SCALED` 須為 `NodeContext.scaledSize`（destination，儲存方向），之後 `scale` 步驟只旋轉、置中，1:1；sampler 則為 `scale` 步驟的濾波器（見 Pass） |
| `post-kernel` | `scale` 步驟之後、`unsigmoidize` 之前（mpv `POSTKERNEL`） | `SCALED`：輸出尺寸，含黑邊，仍在縮放光域；可以 `POSTKERNEL` 綁定 |
| `scaled` | `scale`（與 `unsigmoidize`）之後 | `SCALED`：輸出尺寸，含黑邊；縮放光域不是 gamma 時為顯示線性 |
| `tonemap`（單選） | 取代 `toneMap`；只在 Graph tone mapping 時存在 | `SCALED`：顯示線性 RGB；`NodeContext.sourcePeak`、`targetPeak` 為 `toneMap` 的峰值（`targetPeak` 為 `nil` 時依每幀的 headroom） |
| `output` | `overlay` 之前 | `OUTPUT` |
| `overlay` | 內建 overlay 之後 | `OVERLAY` |
| `dither`（單選） | 取代內建 `dither`；只在 `render.dither` 加 dither 時存在，最後，寫 target | `OVERLAY` |

- **排序**：依 hook，同一 hook 先依偏好順序（模組順序、再依註冊順序）排模組註冊的節點，再依 `render.display-nodes` 的順序排實例的節點（同一實例依 `make` 回傳的順序，如使用者 shader 的 pass）。單選 hook 由第一個綁定成功的節點取代 fallback（`scale` 的 bilinear、`tonemap` 的 BT.2390、`dither` 的 ordered dither），其餘略過；實例的節點掛在單選 hook 時略過（`render.scale chooses the node at scale`）：單選是選單，由 `render.scale` 等在模組註冊的節點中選。
- **單選**：選擇單選 hook 的 Property（`render.scale`、`render.tonemap`、`render.dither`）各為一個 `ExclusiveHookChoice`，其值給出可取得 hook 的節點（全部、無或指定 id）；`NodeScheduler` 以 `RenderOptions.choice(at:)` 依 hook 查出，其餘節點略過。新增一個選擇只加 `ExclusiveHookChoice` 型別、`RenderOptions` 的欄位與 `choice(at:)` 的一列，`NodeScheduler` 不改。
- **綁定**：只接受 runtime 為使用中 `DisplayRuntime` 的 `ShaderNode`。`colorSpace` 與 hook 不同的節點略過：`plane`、`plane-scaled`、`native` 為 `yCbCr`，`linear`、`tonemap` 與縮放光域為 linear 時的 `pre-kernel`、`scale`、`post-kernel`、`scaled` 為 `linearRGB`，sigmoid 時的 `sigmoid`、`pre-kernel`、`scale`、`post-kernel` 只接受不指定者，其餘為 `nonlinearRGB`；不在縮放光域的 `linear`、`sigmoid` 不存在，掛在其上的節點略過。略過的節點與原因列在 `Compiled.skipped`。
- **平面**：`plane`、`plane-scaled` 的節點指定平面（`.display(.plane(.luma))`，`VideoPlane` 同 mpv 的 `LUMA`、`CHROMA`、`ALPHA`、`RGB`、`XYZ`）；runtime 皆直接取樣 `VideoPixelFormat` 的平面，`alpha`、`rgb`、`xyz` 與單平面 luma 的 `chroma` 略過，`plane-scaled` 只有 `chroma`。`yuvToRGB` 為 identity（R'G'B'）時，節點讀的 Y'CbCr 不存在，`plane`、`plane-scaled`、`native` 的節點全部略過。節點讀正規化的 code value：解碼的平面由 runtime 以倍率換算（mpv `HOOKED_mul`，`Metal4NodePass.inputMultiplier`），節點寫出的紋理與合併平面寫的皆為正規化的 code value。
- **平面的尺寸**：chroma 升取樣以 `plane` 之後的 luma 尺寸為目標，同尺寸則略過（如 KrigBilateral 輸出 luma 尺寸的 chroma）；取樣位置依解碼平面的尺寸與 chroma location 換算，與 luma 紋理的尺寸無關。解碼與合併的 `CHROMA` 的 `TextureTransform` 含 chroma location（`DisplayStep.ChromaUpsample.transform(chromaSize:)`，同 libplacebo；解碼的平面不在紋理表，runtime 依來源算出同一值），轉換與合併依 luma、chroma 紋理各自的 offset 取樣，故節點可移動 chroma（如 `//!OFFSET ALIGN` 輸出對齊來源的 chroma）。`main` 的畫面為 luma（或 `NATIVE`）的尺寸與 offset，`scale` 只處理剩餘倍率（如 luma 預放大 2 倍後降到輸出）。
- **合併**：有節點掛在，或在該 hook 之後綁定（單選 hook 的節點須為所選者）`CHROMA_SCALED`、`NATIVE`，或三平面時的 `CHROMA`，才加合併平面的 pass（`FusedPass.Fetch.planes`）；沒有時 plan 與現況相同。`CHROMA_SCALED` 已是 luma 尺寸的一張紋理（4:4:4 雙平面、或節點輸出）時不合併。
- **縮放器**：Property `render.scale` 選 `scale` 的實作：`bilinear`（預設）為內建的 fallback，`auto` 為偏好順序中第一個綁定的 `scale` 節點，其他值為該 id 的節點，不存在或綁定失敗時為 bilinear。唯讀的 `render.scalers` 依偏好順序列出已註冊的 `scale` 節點 id（模組啟用、停用時更新）。不需縮放（輸入已是 `scaledSize` 且 offset 為 0）時 `scale` 節點略過。
- **規格**：依序呼叫 `configure`，輸入為前一步的 `NodeSpec`（解碼的平面為其尺寸，luma 以 `r16Float`、chroma 以 `rg16Float` 表示），`NodeContext.bindings` 為綁定紋理的 `NodeSpec`，`nativeSize` 為 `NATIVE` 的尺寸：Display Graph 來源的尺寸（Frame Graph 之後），之前的節點在 `plane(luma)` 或 `native` 改變尺寸後為其輸出的；在 plane hook 為 luma 目前的尺寸。只需要它的節點不必綁定 `NATIVE`，省下合併平面的 pass；這些節點之前的尺寸在每幀的 `FlowFrameInfo.size`。`scale` 的 sampler 輸出須沒有 offset（`scale` 步驟直接放置它）。`scale` 之後的節點須維持輸出尺寸、offset 為 0；逐像素節點須維持尺寸與 offset；scratch 紋理須有尺寸，sampler 不得有；取代畫面的輸出，格式的通道數不得少於 hook 的畫面（luma、alpha 平面 1，chroma 2，其餘 3），否則之後的步驟讀到 0；`configure` 拋錯或違反者略過（如 `writes r16Float, but the picture at main has 3 channels`）。
- **座標**：節點輸出的 `TextureTransform` 登記在紋理表（`DisplayTexture.transform`），由讀它的 `scale` 補償。
- **Pass**：非 sampler 的 `ShaderNode` 獨占一個 pass；其餘步驟照 [Pass 切分](#pass-切分) 合併。沒有節點時 plan 與 Minimal 相同。
    - **Sampler**：`NodeDescriptor.isSampler` 的節點不另成 pass，而是一個 pass 的取樣（fetch）：讀 hook 的紋理，之後的步驟併入同一 pass，其輸出不寫成紋理（如 `scaled` 的銳化與其後的步驟同一 pass）。即 fused pass 的 fetch（`FusedPass.Fetch.sampler`）：在 `scale` 為 `scale` 步驟的濾波器，以輸出座標取樣，旋轉、置中一併完成，省下寫出、讀回 `SCALED`（升頻到 4K 每幀約 133 MB）；其他 hook 為 1:1 取樣。sampler 的輸出不寫成紋理；hook 的紋理只在 pass 結束處寫出。
- **載入**：`DisplayCompiler` 以載入時 `ComponentStore` 的節點編譯，換 plan 時沿用；runtime 拒絕含節點的 plan 時改用不含節點的 plan（見[編譯](#編譯)的候選 plan），原因記在 log。縮圖不套用節點。
- **節點變更**：播放中模組註冊或 `unregister` 節點（同 runtime 時）或 Display 實例換新不重新載入：`PlayerSession` 把此時的節點交給 `DisplayBinding.setNodes`，以新節點重新編譯；節點與目前的不同（依識別與順序）時即使 plan 相同也建立新的 pipeline，新節點須先準備，期間舊 pipeline 照常繪製。節點相同、只有所屬項目或 bypass 不同時，plan 與其節點都相同就不建 pipeline；參數不同時同下方的參數。plan 略過的節點與原因（含 hook 未觸發；runtime 拒絕含節點的 plan 時為 `pipeline failed: …`）記在 log，並與各節點所在的 pass 一起列在 `PlayerStatistics.nodes`（見[統計](player-api.md#統計)）。
- **參數**：節點讀的 Property（如模組登記的強度）列在 `NodeDescriptor.properties`，編譯時其值經 `NodeContext.properties`（實例的參數經 `NodeContext.arguments`）交給 `configure`，`configure` 因此只依輸入與 context 決定；`PlayerSession` 以 `observe(property:)` 觀察這些名稱，改變時重新編譯。值不在 plan 中，而在節點每個 plan 的狀態：`configure` 把 `encode` 要讀的放進 `NodeTextures.state`，runtime 隨 pipeline 保存、每次 `encode` 傳入（`Metal4NodePass.state`），GPU 用完該 pipeline 的幀後釋放，所以舊 pipeline 不會讀到新值，節點也不必以 atomic 跨 plan 共用。值改變後的下一次編譯即使 plan 相同也建新 pipeline（PSO 取快取，同色彩調整），新的狀態因此到 `encode`，新 pipeline 不沿用保留的畫面，暫停時當前幀也以新值重畫（PIPE-04）；沒建成 pipeline 的候選（plan 未變、待準備、被拒絕）的狀態立即釋放。

### 編譯

`DisplayBinding` → `DisplayCompiler.compile` → `DisplayGraph.compile` → `DisplayConnection.makePipeline`。`DisplayGraphInput` 由來源的 `StreamSpec`（`VideoFormat` 加解碼器的排列，`StreamSpec(video:pixelFormat:)`）、`RenderOptions` 與 `DisplayTarget` 組成（`DisplayGraphInput(source:options:target:overlay:)`）；`RenderOptions` 集中 plan 依賴的使用者屬性（`video.rotate`、色彩調整、`render.*`），播放與縮圖共用。`compile(_:nodes:)` 另收模組的節點（`DisplayNodes`），回傳 `Compiled.nodes` 供 `makePipeline`。`compile` 回傳 plan 與 `DisplayCost`（pass 數、紋理峰值、每幀讀寫量）；成本不在 plan 中，runtime 看不到，供 log、統計與測試。只在來源格式（含換用輸出格式不同的解碼器，`DisplayBinding.setSource` 收新的 `StreamSpec`；只有 `frameRate`、`timeGrid` 不同時不重新編譯，只重算 `FrameRateRange` 與 `RenderLoop` 的停頓間隔、名目幀長）、輸出尺寸、螢幕 EDR headroom、`video.rotate`、色彩調整、`render.scale`、`render.scale-light` 或節點讀的 Property 變化，或接上、拆下 overlay 佇列（啟用、關閉字幕軌）時重新編譯；`DisplayPlan` 與上次相同、節點與其讀的值也未變時不重建 pipeline。色彩調整的值在 plan 中，按住鍵時每次都換 pipeline，但 PSO 取快取、不重編 shader（見 [DisplayRuntime](#displayruntime)）。

**準備**：main actor 不編譯 pipeline state。候選 plan 的 runtime 回報未準備（`isPipelinePrepared`）時，compiler 不建 pipeline、回傳該候選（`needsPreparation`），plan 不變；`DisplayBinding` 以 `@concurrent` 在背景呼叫 `preparePipeline`，完成後依當時的狀態重新編譯，此時 PSO 已在快取。期間舊 pipeline 照常繪製，`Presenter.apply` 與 `OverlayTarget` 也等新 pipeline 建好才換。

- **一次一個**：每個 binding 同時只有一個準備；期間的變更（如按住色彩調整鍵）不另開，由完成後的重新編譯取最新狀態，被取代的 plan 不準備也不套用。PSO 與輸出尺寸無關，期間的視窗縮放在完成後直接建立。
- **不重複**：準備過的 plan 即使 runtime 仍回報未準備（準備失敗）也直接 `makePipeline`，由它拋錯，故每個候選在建好 pipeline 前至多準備一次。
- **overlay**：回傳 `needsPreparation` 時記下這次是否含 overlay，期間的重新編譯沿用；準備後仍被拒時恢復成準備前的值，同立即被拒（見下）。
- **載入**：`DisplayBinding.start` 等準備完成再建第一個 pipeline，含 overlay 的 plan 也是；prewarm 完成後 Minimal plan 不需準備，全程同步。等待期間載入被取代或停止時，`start` 不套用任何東西、不接上 loop，拋出 `CancellationError`。
- **停止**：`unbind` 取消準備，完成後不再重新編譯；runtime 的編譯仍會完成，只填入快取。
- **Signpost**：`Make` 的 `display pipeline`（main actor 上的編譯與建立）、`prepare display pipeline`（背景準備）與 `pipeline state`（每個 PSO 的編譯）。

**逾時 bypass**（PIPE-09）：播放中 `PlaybackMonitor` 每次輪詢（`positionInterval`，不另喚醒）時，`DisplayBinding.judgeSlowNodes` 讀 `passTimes(for:)`：節點所在 pass 的 `recentMinimum`（實例為其各 pass 的合計）大於一幀顯示的時間，即最近 8 個量到的幀都超過時，`DisplayCompiler` 不再把它交給 `DisplayGraph`，以不含它的 plan 重建，播放不中斷；之後自動再試。

- **期限**：刷新間隔（`FrameRateRange.preferred` 的倒數）與幀長除以播放速度兩者取長，如 24p 在 120 Hz 為 41.7 ms：pass 本身就比一幀顯示得久，GPU 已跟不上影片。幀率未知時不 bypass：其幀可能顯示得比刷新間隔久得多。
- **範圍**：實例的耗時可能分散在多個 pass（如 Anime4K 的 9 個），故以同一實例在 plan 中各 pass 的 `recentMinimum` 合計判斷，為其每幀耗時的下限；任一 pass 未滿 8 個量到的幀時不判斷。各 pass 互相依賴（`//!SAVE`、`//!BIND`），逾時即 bypass 該實例的所有節點；模組註冊的節點逐 pass 判斷，只 bypass 該節點；sampler 的 pass 含內建步驟，以整個 pass 判斷。
- **原因**：`NodeStatus.bypassReason`（如 `user-shader.x.glsl took at least 52.1 ms of GPU time per frame over its 9 passes, over the 41.7 ms a frame shows; runs again after 30 s of playback`，以實例的類型 id 稱之；模組的節點與單一 pass 的實例為節點 id，如 `x.glsl#0@MAIN took at least 52.1 ms of GPU time per frame, over the 41.7 ms a frame shows; …`），記在 log（第一次為 error，再試與再試失敗為 info）並顯示於「處理」頁面、統計 OSD 與 MCP `statistics`。
- **自動再試**：慢常是一時的：macOS 因溫度或 CPU 長時間滿載壓低 GPU 時脈時，同樣的工作可慢 4 到 10 倍（M4 Max 上 Anime4K 的 A、HQ 於 1080p 由 6.8 ms 變成 30–66 ms）。bypass 30 秒後再執行該節點，每失敗一次間隔加倍，至多 8 分鐘（`SlowNodes`）；執行滿 8 分鐘沒有超時才從 30 秒重新計算，因此間隔到頂後、重新計算前，不論節點一直太慢或每次撐一陣子才變慢，每 8 分鐘至多換上一次。執行期間沒有 `bypassReason`。
    - **成本**：再試的節點在 8 個量到的幀內判斷；執行 1 到 10 秒間，每幀平均超過期限兩倍者有兩個量到的幀即 bypass；之後新的 pipeline（如視窗縮放）的頭幾幀較慢不算。GPU 落後時至多 3 幀在途而同時只量一幀，故每次失敗約 1 到 2 秒（每幀超過 250 ms 者更久，1 秒者約 4 秒）、至多約 30 幀比一幀顯示得久，另換兩次 pipeline（節點與 PSO 都已準備，不重編 shader）；pipeline 建立失敗時照樣不含它，略過原因為 `pipeline failed: …`，到下次重新編譯再試。一直太慢的節點在兩小時的 24p 影片中至多再試 18 次，慢的幀不到 0.35%。
    - **時間**：只計播放中且兩次輪詢間畫了新幀的時間，以輪詢的間隔累加，不另設 timer；暫停、seek、視窗被遮住與等待資料時不計。
    - **多個節點**：前一個再試的節點執行滿 10 秒或再次被 bypass 後才試下一個，一次只判斷一個；各節點只看自己的耗時、有自己的間隔。使用者關閉的實例不計時，也不擋其他節點。
- **立即再試**：以下改變清除其記錄，間隔也從 30 秒重新計算，只清除改變者：換新的節點（清單、`//!PARAM` 的 `CONSTANT`／`DEFINE` 重新建立節點）、讀的 Property 改變的節點（如 `render.sharpen`）與參數改變的實例，各連同其實例的其他節點；換片時全部清除。節點改變或剛 bypass 後到新 pipeline 建好前不判斷：目前 plan 的耗時屬於被取代的節點。

**候選 plan**：`DisplayCompiler`（`FlowEngine`，控制平面）依序嘗試，取第一個 runtime 接受或不需建立 pipeline 者：

1. 含 overlay（接上佇列時）與模組的節點。
2. runtime 拒絕而 plan 有節點時，不含節點。
3. 尚無 pipeline 時（載入，或載入時 target 尚無尺寸），含 overlay 者都被拒時不含 overlay，同樣先含節點、再不含；已有 pipeline 時保留它。

`DisplayGraph.compile` 失敗（如 target 尚無尺寸）或 plan 與目前相同時不建 pipeline，沿用目前的，並記下這次是否含 overlay；全部被拒時拋出最後一個錯誤，plan 與是否含 overlay 不變（準備過者恢復成準備前的值）：載入時使 `load` 失敗，之後只記 log、保留目前的 pipeline。compiler 只在 pipeline 建好後回傳新 plan，`DisplayBinding` 才 `Presenter.apply`、交出 `OverlayTarget` 並交給 Render 執行緒；compiler 不經 Render 執行緒，以 mock runtime 測試。

```mermaid
flowchart TD
    subgraph Input["DisplayGraphInput"]
        Src0["StreamSpec<br/>VideoFormat 的 size / color / hdr / geometry<br/>+ VideoDecoder.outputFormat"]
        Opt["RenderOptions<br/>video.rotate / brightness / contrast /<br/>saturation / gamma / render.*"]
        Tgt["Presenter.target<br/>size / headroom"]
        Ovl["overlay<br/>（bind 時的字幕軌、DisplayBinding.setOverlays）"]
    end

    Input --> Compile["DisplayGraph.compile"]
    Compile -->|"throw（如 emptyOutput）<br/>try? → nil"| Nil["不建 pipeline<br/>沿用既有的（載入時則尚無）"]
    Compile --> Resolve["color.resolved<br/>ColorApproximation（近似）<br/>geometry.rotated<br/>letterbox(displaySize, in: output)<br/>output(color, hdr, headroom)"]
    Compile --> Steps["StepBuilder<br/>步驟與 hook 標記"]
    Steps --> Split["PassSplitter.split"]
    Split --> Plan["DisplayPlan<br/>source / output / geometry<br/>passes / textures / writesOutput"]
    Resolve --> Plan
    Plan --> Cost["DisplayCost<br/>（只在核心）"]

    Plan -->|"與上次相同則略過"| Ready{"isPipelinePrepared"}
    Ready -->|"否：needsPreparation"| Prepare["背景 preparePipeline<br/>Metal4Context 背景編譯 PSO<br/>舊 pipeline 照常繪製"]
    Prepare -->|"完成後依當時狀態重新編譯"| Input
    Ready -->|"是"| Runtime["Metal4DisplayConnection.makePipeline"]
    Runtime --> VDP["Metal4DisplayPipeline.init → DisplayEncoder"]
    VDP --> Program["DisplayProgram<br/>(不能執行的 plan 丟 unsupportedPlan)"]
    VDP --> PSO["Metal4Context.pipelineState(for:)<br/>快取的 compute PSO（與 drawable 格式無關）"]
    VDP --> Pool["PassMemoryPool.resources（多 pass）<br/>沿用或重新配置 heap 與 uniforms"]
    VDP -->|"成功後"| Apply["Presenter.apply(plan.output)<br/>layer colorspace / pixelFormat / EDR"]
    Apply -->|"renderThread: loop.setPipeline"| RL["RenderLoop"]
```

`makePipeline` 只為 runtime 不能執行的 plan 拋錯，plan 本身滿足 [Plan 不變式](#plan-不變式)，runtime 不再檢查、不自行近似。`FlowMetal` 只拒絕：`OutputColor` 不是 `LayerFormat` 一對一對應的組合（見[輸出色彩](#輸出色彩)）；節點不是本 runtime 的 `Metal4ShaderNode`／`Metal4SamplerNode`，或 `prepare` 失敗。`unsupportedPlan` 使 `makePipeline` 失敗，`DisplayCompiler` 改試下一個候選 plan：載入時全部被拒則 `load` 失敗，重新編譯時只記 log、保留舊 pipeline。違反不變式是核心的錯誤，不經候選 plan 掩蓋：`FlowMetal` 只在解析 pass、紋理與節點時以 `precondition` 停止，其餘不檢查。

**重新編譯觸發點**：

```mermaid
flowchart LR
    Resize["視窗大小 / scale / 螢幕（含 EDR headroom）"] --> TC["PresenterClient.displayTargetDidChange"]
    TC -->|"PresenterBridge<br/>Task @MainActor"| Re["DisplayBinding.recompile"]
    VR["observe(.videoRotate)<br/>observe(.videoBrightness …)"] --> Re
    Sub["DisplayBinding.setOverlays<br/>（overlay 佇列接上或拆下）"] --> Make
    Src["DisplayBinding.setSource<br/>（換用輸出格式不同的解碼器）"] --> Make
    Load["load：pipeline = built 後同步呼叫<br/>（見建立期）"] --> Re
    Re --> Rate{"FramePacing 依 target.refreshRateRange<br/>算出的 FrameRateRange 與上次不同"}
    Rate -->|"是"| Pref["Flow.Render：setFrameRateRange"]
    Re --> Make["DisplayCompiler.compile"]
    Make -->|"新 plan"| Set["setPipeline + requestRedraw<br/>OverlayTarget 交給字幕"]
    Make -->|"未準備"| Prep["背景 preparePipeline（一次一個）"]
    Prep -->|"完成後"| Make
    Make -->|"plan 相同或 compile 失敗"| Skip["不重建"]
```

只有刷新率變化時 plan 相同，不重建 pipeline，`FrameRateRange` 有變才重設。視窗大小的完整路線見[縮放](#縮放)。

### Pass 切分

中間紋理的讀寫是主要成本（4K `rgba16Float` 每多一個 pass 約多讀寫 133 MB），故 `PassSplitter` 盡量把步驟併入同一 pass。內建步驟（與 sampler）的 pass 為 `FusedPass`，以固定順序的欄位表示 kernel 依序執行的步驟，每個至多一次：fetch（來源的每個平面經 `chromaUpsample`、`yuvToRGB`、`colorAdjust`，或一張紋理，或以 sampler 節點取樣一張紋理）、`scale`、`linearize`、`sigmoidize`、`unsigmoidize`、`delinearize`、`toneMap`、`encode`、`overlay`、`dither`；不合法的順序無法表示，欄位的值與組合由 `PassSplitter` 與 `DisplayGraph` 保證（見 [Plan 不變式](#plan-不變式)）。`PassSplitter` 依 hook 順序逐步放入欄位：

- 步驟的欄位未佔用，且在已設定的欄位之後時，併入當前 pass，中間值留在暫存器；欄位已佔用或順序倒退時結束當前 pass 並寫出紋理，開新 pass。
- fetch 只開始 pass：來源的步驟只在第一個 pass；sampler 節點（含以其為濾波器的 `scale`）在其前切開，讀前一個 pass 寫出的紋理，之後的步驟接在同一 pass。sampler 即該 pass 的取樣方式，其後的 bilinear `scale` 另開 pass。
- `scale`（硬體 bilinear）以輸出座標取樣 fetch（同 libplacebo）；先內插再做非線性的 fetch 步驟，屬可接受的近似。chroma 也是 bilinear 且沒有節點時，整條管線只有一個 pass。縮放光域不是 gamma 時，`scale` 在 `linearize` 之後，順序倒退而另開 pass。
- `overlay` 在輸出座標取樣自己的紋理，對影像是逐像素，接到最後一個 pass；`dither` 再接在其後，重繪時隨 `overlay` 一起執行。
- **節點**：非 sampler 的 `ShaderNode` 為 `NodePass`，前後都切開；其後的 `scale` 在下一個 pass 以輸出座標取樣節點的輸出。
- **平面**：plane hook 的節點讀解碼的平面或之前寫出的平面紋理；合併平面的 pass（`planes`）只做合併、不與其他步驟同一 pass；`source` 的 fetch 讀解碼的平面，`sourceTextures` 讀取代它們的紋理（`FusedPass.SourcePlanes`），之後的步驟照常併入；沒有 plane hook 的節點時 plan 只有 `source`。
- **綁定**：後面的節點綁定的畫面寫出為紋理，故 pass 在該處切開；沒有綁定時不切。
- **`DisplayPlan.writesOutput`**（[ADR 25](../architecture.md#架構決策)）：編譯期決定，有 `overlay` 且不只一個 pass 時為 true，含 `overlay` 的 pass（`DisplayPass.overlay`）另寫出 overlay 之前的畫面 `OUTPUT`（不在紋理表，計入 `DisplayCost` 的寫入量），供只有 overlay 改變的重繪重用：`DisplayPlan.redrawPasses` 為該 pass 的 `overlay` 與 `dither`（改讀 `OUTPUT`）與其後的 pass，成本另列於 `Compiled.redrawCost`。單一 pass 時為 false，overlay 改變時從來源重算，比寫出再讀回 `OUTPUT` 省頻寬。
    - **格式**（`DisplayPlan.keptOutputFormat`）：含 `overlay` 的 pass 寫 `bgra8Unorm` drawable 時為 `rgb10a2Unorm`：該 pass 本來就混合在 clamp 後的畫面上，比 drawable 多 2 bits 足以 dither，重繪與首次繪製相差至多 1 LSB，記憶體與讀寫為 `rgba16Float` 的一半（4K 66 → 33 MB）。其後還有 pass（節點讀未 clamp 的值）、drawable 為 10-bit 或浮點時為 `rgba16Float`。

```mermaid
flowchart TD
    S["下一個步驟"] --> N{"非 sampler 節點"}
    N -->|"是"| Own["切 pass<br/>獨占一個 NodePass"]
    N -->|"否"| F{"當前為 fused pass<br/>且欄位未佔用、在已設定的欄位之後"}
    F -->|"是"| J["併入當前 pass"]
    F -->|"否"| Cut["切 pass<br/>新 fused pass 的 fetch 為前一個 pass 的紋理"]
```

切出的 pass：第一個的 fetch 為來源（`FusedPass.Fetch.source`，讀每個平面）；之後讀前一個 pass 寫出的紋理（`DisplayPass.input`）；最後一個寫 `target`，其餘寫 `rgba16Float` 紋理（見[紋理表](#紋理表)）。內建步驟全部併入同一 pass（4:4:4 沒有 `chromaUpsample`）：

```mermaid
flowchart LR
    subgraph P0["Pass 0 → target"]
        direction LR
        a["chromaUpsample"] --> b["yuvToRGB"] --> c["scale"]
    end
    plane0[("plane.0")] --> P0
    plane1[("plane.1")] --> P0
    P0 --> target[("drawable")]
```

縮放光域的範例：`Golden/nv12-scale-up2x-r0.json`（1080p 以 scale 節點升到 4K，sigmoid）為 3 個 pass：來源 → `linearize` → `sigmoidize` 寫 `SIGMOID`；節點寫 `SCALED`；`scale`（1:1 置中）→ `unsigmoidize` → `delinearize` 寫 target。節點為 sampler 時（`Golden/nv12-sampler-up2x-r0.json`）為 2 個 pass：第二個 pass 以 sampler 為 fetch，`scale` → `unsigmoidize` → `delinearize` 寫 target。`Golden/p010-pq-scale-down2-3x-r0.json`（PQ 降頻）為 gamma，沒有光域步驟。

**範例 plan**：`Packages/Core/Tests/Kernel/FlowGraphTests/Golden/nv12-down2-3x-r90.json`，1920×1080 NV12、旋轉 90°，輸出 720×1280 `bgra8Unorm`。

```mermaid
flowchart LR
    src["source<br/>1920×1080 nv12<br/>bt709 limited, chroma left"] --> p0["pass 0<br/>chromaUpsample → yuvToRGB → scale"]
    p0 --> out["target 720×1280 bgra8Unorm<br/>destination (0,0,720,1280)"]
    cost["DisplayCost<br/>passCount 1<br/>textureBytesPeak 0<br/>read 3,110,400 B<br/>write 3,686,400 B"]:::note

    classDef note fill:#f6f6f6,color:#555
```

### 紋理表

pass 之間的紋理以名稱登記在 `DisplayPlan.textures`（名稱、尺寸、格式），依 hook 以 mpv 的名稱命名（同 mpv `BIND`、`SAVE`）：

- **輸入與輸出**：fused pass 的 fetch 讀來源的每個平面或一張具名紋理，`NodePass` 讀一張具名紋理（皆為 `DisplayPass.input`）；`NodeDescriptor.readsInput` 為 false 的節點只讀綁定，runtime 仍傳入輸入，但其記憶體可能已給其他紋理，節點不得綁定；`PassOutput` 為 `target` 或 `texture(name)`（golden 中為 `texture.MAIN`）。pass 可讀之前任何 pass 寫出的紋理，不限前一個。
- **命名**：`PassSplitter` 以畫面最後到達的 hook 命名 pass 寫出的紋理（步驟清單中的 hook 標記，不進 plan）：到達 `native`、`main`、`linear`、`sigmoid`、`scaled`、`output`、`overlay` 時為該名稱（`tonemap` 為 `SCALED`），`pre-kernel`、`scale`、`post-kernel`、`dither` 沿用之前的名稱；hook 之後的步驟（節點或內建）寫出該 hook 的名稱，取代 `scale` 者為 `SCALED`、取代 `tonemap` 者為 `OUTPUT`。plane hook 的節點與合併平面的 pass 不改變畫面，寫出 `LUMA`、`CHROMA`、`CHROMA_SCALED`、`NATIVE`。節點因此讀 [Hook Points](#hook-points) 表所列的紋理。每個名稱只寫一次，同一 hook 再次寫出時加上編號（如 `MAIN2`）；`OUTPUT` 保留給 `writesOutput` 的紋理，紋理表從 `OUTPUT2` 起；解碼的平面為 `PLANE0`～`PLANE2`，不在紋理表。
- **綁定**（mpv `BIND`）：節點以 `NodeDescriptor.bindings` 列出輸入之外要讀的紋理名稱：hook 的名稱（`LUMA`、`CHROMA`、`CHROMA_SCALED`、`NATIVE`、`MAIN`、`LINEAR`、`SIGMOID`、`PREKERNEL`、`POSTKERNEL`、`SCALED`、`OUTPUT`）指該 hook 目前為止最後的畫面，或之前節點存下的名稱；編譯時解析成 plan 中的紋理（`NodePass.bindings`）。存下的名稱（hook 的名稱除外）依範圍解析：實例的節點以其實例、其他節點以註冊它的模組為範圍，綁定先找同範圍最後存下者，再找任何節點最後存下者（相容 mpv 跨檔案的 `//!BIND`），名稱因此不必加前綴；沒有的名稱（尚未到達的 hook、不存在的平面）使該節點略過。綁定的畫面在 fused pass 中間時，pass 在該處切開並寫出（只有被綁定才寫出）；未合併的解碼平面直接綁定，不另加 pass。sampler 不綁定、不存紋理，也不掛在 `main` 之前（其 pass 以 R'G'B' 讀輸入，不換算解碼的平面）。
- **存下**（mpv `SAVE`）：`NodeDescriptor.savedTexture` 使節點的輸出以該名稱存下，hook 的畫面不變，尺寸不受 hook 限制；單選 hook 的節點不存，以解碼平面的名稱存下者略過。名稱與 hook 相同時同樣不取代畫面，只是之後綁定該名稱取得存下的紋理；mpv 的 `//!SAVE` 為所掛 hook 的名稱時等同取代畫面，前端應改為不存下。沒有節點綁定而它結束 plan 時，另加一個 pass 把畫面寫到 target。
- **格式**：內建步驟寫 `rgba16Float`，只合併 Cb、Cr 的 pass 寫 `rg16Float`；節點寫 `NodeSpec` 的格式（`TextureFormat`，與 scratch 紋理同一型別），須容納 hook 畫面的通道（見 [Hook Points](#hook-points) 的規格），存下的紋理不限。4K 的 luma 以 `r16Float` 為 16.6 MB，`rgba16Float` 為 66 MB，讀寫頻寬同比例；heap 與 `DisplayCost` 皆依格式計算。
    - **缺少的通道**：讀取時為 0，alpha 為 1，解碼的平面、合併的 chroma 與節點的 `r16Float`、`rg16Float` 皆同；使用者 shader 的 `NAME_tex` 因此讀到與 libplacebo 單、雙通道紋理相同的值。sampler 只在 `main` 之後，讀的畫面都有 RGB。
    - **使用者 shader**：輸出固定為 `rgba16Float`：同 libplacebo，後面的 pass 讀得到 `hook()` 寫入的四個通道，包括掛在 `LUMA` 的 pass。
- **Scratch**：節點在 pass 內的中間紋理（如多次 dispatch 之間）由 `configure` 回傳的 `NodeTextures.scratch` 宣告尺寸與格式（`TextureFormat`），不具名、不在紋理表，記在 `NodePass.scratch`；只在該 pass 存活，內容在 pass 開始時未定義。節點不必依尺寸自行配置或保留每個 plan 的狀態。
- **生命週期**：從寫出的 pass 到最後一個讀取（含綁定，不含不讀輸入的節點的輸入）的 pass（`DisplayPlan.lifetime(of:)`，核心與 runtime 共用），scratch 紋理為其節點的 pass；`DisplayCost.textureBytesPeak` 為同一個 pass 期間存活的紋理總和，其餘可 aliasing。每幀讀取量依每個讀取的 pass 計算，不含 scratch 紋理。

### DisplayRuntime

`Metal4DisplayRuntime`（`FlowMetal`）：

1. **配對**：接受 `FlowMetal` 的 presenter。`connect` 建立 `Metal4DisplayConnection`，持有該 presenter 的 `FrameSubmitter`（command queue、frame slot、`MTLSharedEvent`、argument table、uniform ring）與其 `SurfaceResidency`（來源平面與 overlay 各一個 `SurfaceTextureCache`、residency set、各 slot 待移除的紋理、快取統計），並把 presenter 的 destination residency set（`CAMetalLayer.residencySet`，或 offscreen 目標自建的）加入 queue；`MetalLayerPresenter` 在此取得 device。`acceptedPixelFormats` 為所有 `VideoPixelFormat`，`DisplayProgram` 皆能取樣。
2. **只用 compute**：所有 pass 皆為 compute kernel，不用 render pass（[ADR 17](../architecture.md#架構決策)）。驅動依行程用過的 encoder 種類配置 GPU context（M4 Max：compute 160 MB、render 224 MB、兩者並用約 290 MB），單一種類最省且路徑單純。kernel 直接寫 drawable，所以 `framebufferOnly = false`；代價是 drawable 失去無損壓縮（IOSurface 由 `&BGA` 變為 `BGRA`），WindowServer 合成時多讀頻寬；HDR tone mapping 的慢路徑以 `rgb10a2Unorm` 避開（見[輸出色彩](#輸出色彩)）。blit 不能寫 `framebufferOnly` 的 drawable，公開 API 也建不出 compute 可寫的壓縮 IOSurface，故接受此代價。
3. **編碼**：`DisplayEncoder` 由 plan 建立（每個 pass 的 `DisplayProgram` 與 pipeline state；`DisplayProgram` 把一個 `FusedPass` 轉成 `KernelVariant` 與 uniforms，primaries 矩陣、PQ 與 BT.2390 參數取自契約的 `ColorPrimaries.conversion(to:)`、`PerceptualQuantizer` 與 `DisplayStep.ToneMap.eetf(targetPeak:)`），把一幀的 uniforms 寫進 uniform 區段、綁定 argument table 並 dispatch；`Metal4DisplayPipeline` 與縮圖的 `Metal4ImageRenderer` 都經它編碼，只差在 command buffer、argument table 與 uniforms 由誰持有。單 pass 與多 pass 共用同一條編碼路徑與 uniform、overlay 的綁定；單 pass 是只有一個 kernel pass、沒有 `DisplayResources` 與 barrier 的特例，uniforms 寫在呼叫端的區段。
    - **平面**：`FusedPass` 的 fetch 讀解碼的平面，或節點寫出、取代它們的紋理（`FLOW_FC_PLANE_TEXTURES`：luma、合併的 Cb、Cr 各一位，以正規化的 code value 反量化），或 `NATIVE`（`FLOW_INPUT_NATIVE`）；合併平面的 pass 以 `FLOW_FC_MERGE` 寫出正規化的 code value（Y'CbCr，或只有 Cb、Cr；單平面 luma 以中性色度補上）。chroma 的取樣位置依解碼平面的尺寸與 chroma location，加上 luma 紋理、減去 chroma 紋理的 offset；chroma 已在 luma 尺寸時以 luma 座標取樣。
    - **多 pass**：所有 pass 編進同一個 compute encoder，其間的 `barrier`（含 aliasing 的 `resourceAlias`）在建立 `DisplayEncoder` 時依 plan 決定：pass 讀到上一個 barrier 之後的 pass 寫的記憶體，或寫到它們讀寫的記憶體時，才等之前的 pass，其餘並行。記憶體以紋理在 heap 中的範圍比較，aliasing 共用的也算，target 自成一份；解碼的平面與 overlay 沒有 pass 寫，不計。量各 pass 的幀（見計時）每個 pass 前都等，時間才各自獨立。節點自己的資源由多個 pass 讀寫時（如使用者 shader 的 storage，見 [UserShaders](modules.md#usershaders)），由節點在 dispatch 前自加 barrier。開頭以同樣的 visibility 另等前一幀，因為各幀共用暫存紋理與 `OUTPUT`，換 pipeline 後同一記憶體上是另一種格式與位置的紋理。`FusedPass` 以 `flow_display` 執行，讀來源平面或前一個 pass 的 R'G'B'（`FLOW_FC_INPUT`）；`NodePass` 呼叫 `Metal4ShaderNode.encode(_:pass:)`，`Metal4NodePass` 帶節點此 plan 的狀態（`state`）、輸入輸出（紋理表的 `MTLTexture`、解碼的平面或 target）、輸入的 offset（`DisplayTexture.transform`）與倍率（`inputMultiplier`，解碼的平面換算為正規化的 code value，其餘為 1）、綁定的紋理（`bindings`，每個帶 offset 與倍率，Render 執行緒建立時不配置）、scratch 紋理（`scratch`，private、可讀寫，節點在自己的 dispatch 之間自加 barrier），以及該幀專用的一段 uniforms，節點每幀寫入常數不會改到 GPU 仍在讀的幀。
    - **節點**：`makePipeline` 只接受 runtime 為 Metal 4 的 `Metal4ShaderNode`，與 sampler 的 `Metal4SamplerNode`，並以 `prepare(device:)` 確認能在該 device 執行；`prepare` 也在背景的 `preparePipeline` 呼叫，可能同時在多個執行緒（Render 除外），節點須以執行緒安全的方式快取自己的狀態。`Metal4Context` 以物件識別（弱參照）記下 `prepare` 成功的節點，節點都已準備且 PSO 都在快取時 plan 才算已準備：同型別與 id 的新實例（如模組重新啟用）仍先在背景準備一次；節點可提供自己的 residency set，每幀加入 command buffer：同一節點可離開 plan 又在之後的 plan 出現，不能像 `PassMemory` 依序移出 queue。測試與 Benchmark 用的 `InvertNode`（1 − R'G'B'）為最小實作。
    - **Sampler**：`Metal4SamplerNode` 不自行 dispatch：`prepare(device:)` 回傳其函式（任意名稱，簽名同 `FlowShader.h` 的 `[[visible]] flow_sample(input, position, scale, uniforms)`，可以 function constant 特化），每幀以 `encode(uniforms:headroom:state:)` 寫入該 pass 專屬的一段 uniforms（`FLOW_BUFFER_SAMPLER`）。其 pass 的 `flow_display` 以 `FLOW_FC_SAMPLER` 特化，以 static linking（`MTL4StaticLinkingDescriptor.privateFunctionDescriptors`）連入，並以 `specializedName` 改名為 `flow_sample`，所以同一個 library 可有多個 sampler。kernel 每個輸出像素呼叫一次，`position` 為映射到輸入的正規化座標（`scale` 含旋轉與 offset 補償，其他 hook 為 1:1），`scale` 為每個輸出像素對應的輸入 texel 數（依輸入的軸）。pipeline 以節點的 `functionKey` 快取（預設為型別與 id；外部模組的 sampler 為節點 id 加實例的參數），鍵相同時函式須相同，`setQuality` 不得改變它。
    - **資源**：多 pass 的記憶體為 `PassMemory`：一個 placement `MTLHeap`、每個 pass 每個 in-flight 幀一段的 uniform buffer，與含兩者的 residency set。connection 的 `PassMemoryPool`（只在控制平面）讓其 pipeline 共用：plan 所需不超過現有、且至少為其一半時沿用，否則依所需重新配置，所以視窗縮放（來源尺寸的紋理）與調整色彩不重新配置；只有一個 pass 的 plan 不需要，pool 隨即放掉。`DisplayResources`（每個 pipeline 一份）把紋理表與各節點的 scratch 紋理依[紋理表](#紋理表)的生命週期（寫出到最後一個讀取的 pass，scratch 為其節點的 pass）放進 heap，不同時存活的紋理共用記憶體，scratch 紋理因在 heap 中隨之 resident；節點的 pass 讀寫其 scratch 紋理所在的範圍，barrier 依此排序 aliasing 的前後 pass；`OUTPUT` 也在 heap，存活於所有 pass。uniform 區段依 pass 再依 slot 排列，與 pass 數無關，故 pipeline 可共用。每幀的 slot 持有 `DisplayResources`（含節點）到 GPU 完成，所以 Render 執行緒釋放 pipeline 不會釋放 GPU 仍在讀的記憶體；節點此 plan 的狀態不論 pass 數也由 slot 持有，sampler 的狀態可能擁有其 uniforms 指向的記憶體。
    - **Residency**：`FrameSubmitter` 在第一個使用某個 `PassMemory` 的幀提交前把它的 residency set 加入 queue，被取代的在最後一個使用它的幀完成後移出（移出前又被使用則留在 queue）。每幀不再 `useResidencySet`，Render 執行緒每幀的配置與單 pass 相同。
    - **重用**：`writesOutput` 的 plan，含 overlay 的 pass 以 `FLOW_FC_WRITES_OUTPUT` 另把 overlay 之前的畫面寫進 `OUTPUT`（格式取自 `DisplayPlan.keptOutputFormat`，不參與 aliasing）。同一幀（同一個 pixel buffer、PTS 與 generation）只有 overlay 改變時只執行 `redrawPasses`，計入 `DisplayCounters.framesRedrawn`；記住的幀屬於 pipeline，新 pipeline 第一次執行全部 pass；drawable 一律與 `OUTPUT` 同尺寸（見[視窗大小影響縮放的路線](#視窗大小影響縮放的路線)）。單一 pass 時 `writesOutput` 為 false（[Plan 不變式](#plan-不變式)）。
4. **合併 pass**：每個 `FusedPass` 為單一 kernel `flow_display`，其欄位依序對應 function constant（平面配置 × matrix × range × bitDepth × adjust × overlay × 光域 × toneMap × encode × dither × sampler；`KernelVariant.functionConstants` 依 `ShaderABI.h` 的 `FLOW_FC_*` 逐一設定）特化；平面配置為雙平面、三平面與單平面 luma（沒有 chroma texture，以中性色度代入），不含 `toneMap`、`colorAdjust`、overlay 的各 12 組 pipeline；adjust、overlay、encode 的值同為轉移函數（`FLOW_TRANSFER_*`：無、SDR、PQ、HLG、linear）：`adjust` 為作用的光域，`overlay` 為輸出的編碼，為無時 overlay 的紋理與參數不在 kernel 內，寫定點 drawable 時另以 `FLOW_FC_CLAMPS_UNDER_OVERLAY` 先 clamp overlay 覆蓋處的畫面，`encode` 為 Graph tone mapping 後的輸出編碼（SDR 或 linear）；`dither` 為位元深度（0 為無）；`toneMap` 為 bool，目標峰值依 headroom 時參數由 `render` 收到的 `VSyncTiming.headroom` 每幀算出；光域為 `linearize`、`delinearize` 的轉移函數與 `sigmoidize`、`unsigmoidize` 兩個 bool，只在 scale 節點前後的 pass 出現，`linearize` 另在 Graph tone mapping 之前；色度取樣與色彩調整的值只改變 uniforms（建立 pipeline 時算好），不另特化；可寫入任何 drawable 格式。
5. **提交**：一幀一個 command buffer（重複使用 command allocator + argument table），最多 3 幀 in-flight，以 `MTLSharedEvent` 控制；slot 用滿時略過該幀，不阻塞。每個 slot 的 command buffer 也重複使用，`PassMemory` 移出 queue 後各 slot 的下一幀改用新的：shader validation 下重複使用的 command buffer 記著用過的 heap 而不持有，heap 釋放後再提交會使 Metal 崩潰。
    - **閒置釋放**：`releaseIdleResources` 等 GPU 完成（上限 1 秒，逾時只放已完成的），再清空各 slot 持有的幀（`CVPixelBuffer`、紋理、`DisplayResources`）與兩個 `SurfaceTextureCache`，紋理立即移出 residency set，`PassMemory` 移出 queue、pool 一併放掉。快取的紋理保留 IOSurface，解碼器釋放後即為其唯一持有者，故不清時已釋放的 pool 仍佔記憶體（4K 10-bit 8 個約 190 MB，記在 `VTDecoderXPCService`）。
6. **Overlay**：plan 有 `overlay` 步驟時，encoder 另持有含 overlay 的一組（依 `Overlay.curve`），在 `makePipeline` 時取得；沒有 overlay 的幀用不含 overlay 的那組，與 Minimal 相同。
7. **Pipeline cache**：`Metal4Context.prewarm` 在模組啟用時於背景同時建立雙平面、不含 `toneMap` 的 12 組 `MTLComputePipelineState` 並快取於記憶體，換 plan 不編 shader；沒有系統 shader 快取時約 60 ms 完成（逐一編譯約 115 ms，M4 Max）。含 `toneMap` 的只用於 SDR 影像，含 `colorAdjust` 的（SDR 12 組、PQ／HLG 只有 BT.2020 10-bit 的 4 組）只在使用者調整時需要，含 overlay 的只在有字幕時需要，單平面 luma 只用於單色影片，三平面只用於軟解，都在 plan 第一次需要時才編譯，以免模組啟用時背景編譯加倍。
    - **準備**：`isPipelinePrepared` 與 `DisplayEncoder` 共用 `DisplayEncoder.kernels(of:nodes:)` 推得 plan 的各組（含 `redrawPasses` 與 overlay），兩者不會不一致；不能執行的 plan（輸出色彩、非本 runtime 的節點）回報已準備，由 `makePipeline` 在編譯前拋錯。`preparePipeline` 先 `prepare` 節點，再同時編譯缺少的各組。首次每組約 7～40 ms，有系統 shader 快取後約 0.1 ms，之後 `makePipeline` 在 main actor 約 0.1 ms 以內（M4 Max）。
    - **編譯執行緒**：`Metal4Compile` 在 GCD global queue 以 `MTL4Compiler` 的同步 API 編譯，佔住 GCD 執行緒、不佔 cooperative pool。不用 compiler 的 `completionHandler:` API：經 LaunchServices 啟動時，其請求送出時讀到已返回的堆疊上的 hash key，行程在 `MTLHashKey::getHashTools` 崩潰（macOS 26）。
    - **共用編譯**：進行中的編譯依 `KernelVariant` 記在快取旁，prewarm 與各次準備等同一組的編譯、不重編；先到的結果留在快取，所有 pipeline 共用同一個 state。prewarm 未完成時載入的準備即等它。同步的 `pipelineState(for:)` 未命中時在呼叫的執行緒編譯：播放時只在準備失敗後的 `makePipeline` 發生，縮圖（`Metal4ImageRenderer`）則在其背景執行緒。
8. **計時**：GPU 時間與錯誤只能從 commit 的 `MTL4CommitFeedback`（GPU 起訖時間與 `error`）得知，寫入 connection 的 `MetalDisplayStatistics`，經 `DisplayConnection.statistics` 回報。feedback handler 使 Render 執行緒每次 commit 多 5 次配置（改以 `MTL4CounterHeap` 取 timestamp 也不省：encoder 寫入 +2、command buffer 寫入 +5、GPU resolve +5.5），故由 `GPUTimingSampler` 抽樣，不量的幀以不帶 commit options 的 `commit` 提交：
    - **逐幀**：presenter 以完成通知回報顯示（`MetalPresenter.frameCompletion`，即 `OffscreenPresenter`）；`statistics` 在最近 2 秒內被讀過（大於讀取端的間隔，如統計 OSD 每 1 秒）；上一個量到的幀失敗，直到有一幀成功。
    - **其餘**：每 16 幀量一幀。`DisplayCounters` 的 GPU 時間與 `gpuErrors` 只含量到的幀：持續的 GPU 錯誤最遲 16 幀內發現、之後逐幀計入，未量到的單一幀錯誤不計。
    - **各 pass**：只有含節點（`NodePass` 或 sampler）的 plan 由 `DisplayPassTimer` 量，沒有節點的 plan 路徑不變。量的幀在第一個 pass 前與每個 pass 後以 precise 粒度寫 timestamp 到 `MTL4CounterHeap`（relaxed 可能只在 encoder 邊界取樣），改掛帶 resolve 的 feedback handler，在 GPU 完成後於 CPU resolve，不經 command buffer 寫入或 GPU resolve；同時只量一幀，heap 只需一幀的 `pass 數 + 1` 個項目。量的幀：每 16 幀中本來就量的那一幀（沒人讀統計時仍能發現逾時）、`statistics` 在最近 2 秒內被讀過的每一幀，pipeline 的第一幀，以及上一個量到的幀各 pass 合計超過該幀的刷新間隔與幀長（取長）時的每一幀，直到沒有或連續 8 幀都超過，使逾時在數幀內確定，耗時分散在多個 pass 的節點也是；核心的期限另含播放速度，可能較長，故不持續逐幀量它不 bypass 的 plan。`passTimes(for:)` 回報 connection 最後建立的 pipeline 各 pass 的幀數、合計與最近 8 幀中最短的，換 pipeline 時從 0 開始。
    - **成本**（M4 Max）：量的幀 Render 執行緒多 3 次配置、約 27K 指令（Micro `Metal4DisplayPipeline.render.node.timed` 14 次、98K，對照 `render.node` 11 次、71K）；沒人讀統計時每 16 幀一幀，該幀多約 8 次配置、136K 指令（`render.node` 的 p99 19 次、207K，原為 11 次、77K），p90 不變，每幀平均約 0.5 次、8.5K 指令。1080p 兩個 `InvertNode` 共 4 個 pass，逐幀量與否 GPU 時間均約 0.67 ms，差異在雜訊內。

## 建立期

```mermaid
sequenceDiagram
    participant App as FlowMac (Main)
    participant S as PlayerSession (Main)
    participant D as DisplayOutput／DisplayBinding (Main)
    participant P as MetalLayerPresenter
    participant R as Flow.Render
    participant B as MediaPipelineBuilder.build (背景)

    App->>App: FlowApp.init：AppModel.activateModules → FlowPlayer（模組啟用，背景預熱 VideoToolbox、音訊）
    App->>App: AppModel.init：FlowPlayer.makeVideoView → MetalVideoView (CAMetalLayer)
    App->>S: attach(view)（視窗建立前，Task.immediate）
    S->>D: DisplayOutput.attach
    D->>R: RenderThread.start()
    D->>P: MetalLayerPresenterFactory.make<br/>layer: bgra8、framebufferOnly = false、BT.709
    D->>D: Metal4DisplayRuntime.accepts → connect<br/>Metal4DisplayConnection：layer.device、FrameSubmitter
    App->>App: VideoSurface.makeNSView 把 view 放進視窗
    P->>P: view 進入視窗 → geometryDidChange → target.size
    App->>S: load(LoadRequest(url))（Task.immediate）
    S->>D: DisplayOutput.prepare → DisplayRoute（元件改變時重新配對）
    S->>B: MediaSource → Demuxer → VTVideoDecoder（outputFormat ∈ acceptedPixelFormats）∥ AudioOutput、AudioDecoder<br/>(IOSurface + Metal-compatible CVPixelBuffer)
    B->>B: SyncController.hold(at: 0)、start()：Demux／VideoDecode／AudioDecode threads
    S->>D: DisplayOutput.bind(route) → DisplayBinding：RenderLoop<br/>DisplayCompiler.compile（有預設字幕軌時含 overlay）→ DisplayGraph.compile
    opt plan 未準備（如含 overlay、prewarm 未涵蓋或未完成）
        D->>D: await 背景 DisplayRuntime.preparePipeline，再 compile
    end
    D->>D: DisplayConnection.makePipeline
    D->>P: makePipeline 成功後 Presenter.apply(plan.output)：drawable 尺寸與 pixelFormat、colorspace、EDR
    D->>R: bridge.loop = loop、setPipeline、setOverlays、setFrameRateRange、activate → startVSync
    S->>D: pipeline、binding 設定後 recompileDisplay()
    S->>S: publish video.display-size<br/>= VideoFormat.geometry + video.rotate
    S-->>App: observe video.display-size → window.fit(video:)
    S-->>App: fileLoaded
    S->>S: playback.paused 為 false 時 play()（音訊輸出在 Flow.AudioControl 啟動）
```

- attach 進行中開始的 `load` 先等它完成，以免在沒有 presenter 時載入而略過影像；App 不需自己排隊，只須在 load 之前開始 attach（`Task.immediate`）。
- `target.size` 為 0（尚未 layout）時 `compile` 丟 `emptyOutput`，`DisplayCompiler` 回傳 `unchanged`，先不建 pipeline，等第一次 layout 觸發重新編譯。
- plan 未準備時 `bind` 等背景的準備，main actor 期間可處理其他工作（如建立視窗）；prewarm 完成後 Minimal plan 不需等待（PERF-02）。
- `Presenter.apply` 由 `DisplayBinding` 在 `makePipeline` 成功後呼叫，plan 相同時不重建也不再套用；在 main thread 設定 layer，不改 `target`，所以不會再觸發重新編譯。
- `DisplayOutput.bind` 期間的 target 變更（如 layout）由 `PresenterBridge` 排入的 `recompileDisplay` 處理時，`binding` 尚未設定而略過；因此 `load` 設定 `binding` 後同步呼叫 `recompileDisplay()` 補上，plan 相同時不重建。
- 視窗尺寸取自 `video.display-size`，不經 `DisplayPlan`：target 尚未 layout、plan 為 `nil` 時也已知道影片尺寸。

## 每幀資料流

預設值見 `EngineConfiguration`：`FrameQueue` 32 格（見[幀數預算](engine.md#幀數預算)）、`videoFrameHighWater` 5（低水位 2）、`PacketQueue` 每軌 1024 格、`packetReadahead` 64（低水位 32）、音訊高水位 0.5 s（低水位 0.25 s）。到高水位後等降到低水位才一次補滿（見[批次喚醒](engine.md#批次喚醒)）。

```mermaid
flowchart TD
    subgraph Demux["Flow.Demux"]
        D1["FFmpegDemuxer 讀 packet"] --> D2["PacketQueue (SPSC)<br/>補到 readahead (64)"]
    end
    subgraph Decode["Flow.VideoDecode"]
        V1["pop packet<br/>(FrameQueue 為空，或補充中且 queued + inFlight < highWater (5)；<br/>queued ≤ lowWater (2) 才開始補充)"] --> V2["VTDecompressionSessionDecodeFrame<br/>(非同步)"]
        V3["EOF：drain → FrameReorder.finish<br/>剩餘幀在此執行緒 push"]
    end
    subgraph VT["VideoToolbox callback"]
        C1["CVPixelBuffer (IOSurface)<br/>nv12 / p010"] --> C2["FrameReorder：依 POC 排序"]
        C2 --> C3["VideoFrameSink.push<br/>濾掉舊 generation<br/>SeekLandingFilter：exact seek 與逐幀留 candidate"]
        C3 --> C4["FrameQueueWriter → FrameQueue.push (SPSC，32 格)<br/>首幀發布 videoReady"]
    end
    subgraph Render["Flow.Render（每個 vsync）"]
        R1["CAMetalDisplayLink.Update<br/>取得 drawable"] --> R2["PresenterBridge → RenderLoop.vsync<br/>DisplayTimebase：t = clock(presentationTime + latency)，讀一次時鐘"]
        R2 --> R3["FrameScheduler → FrameSelector.select<br/>pts ≤ t 的最新幀，margin = interval / 4"]
        R3 -->|"幀、overlay 或 plan 有變"| R4["Metal4DisplayPipeline.render"]
        R3 -->|"沒變"| R9["不畫，畫面維持"]
    end
    D2 --> V1
    V2 --> C1
    V3 --> C3
    C4 --> R3
    R3 -.->|"FrameQueue.pop／dropStale 後 count ≤ lowWater：喚醒 decode"| V1
    C2 -.->|"framesInFlightDidDecrease（count ≤ lowWater）、舊 generation 丟棄：喚醒 decode"| V1
    V1 -.->|"PacketQueue.pop 後 count ≤ packetLowWater (32) 或原本已滿：喚醒 demux"| D1
    D2 -.->|"ring 由空轉非空：喚醒 decode"| V1
    R4 --> G["GPU：Display.metal"]
    G --> Comp["系統 compositor"]
    Comp -->|"presentedHandler"| L["PresentationLog → PresenterBridge.frameDidPresent<br/>（只在 presentedTime > 0）<br/>PresentationLatencyEstimator 指數平均（1/8）<br/>PlaybackStatistics 只讀取"]
    L -.->|"回饋到下一個 t"| R2
```

### `Metal4DisplayPipeline.render`

每個 skip 都計入 `MetalDisplayStatistics.recordSkip`，並回傳 `RenderResult`：畫不了這一幀（下方 3 的來源問題）為 `rejected`，其餘 skip 為 `deferred`，由 `RenderLoop` 在下個 vsync 重畫：

1. `surface.currentDestination()`：這個 vsync 的 drawable；沒有則 skip。尺寸或 pixelFormat 與 `plan.output` 不同（`Presenter.apply` 已套用下一個 plan，pipeline 還沒換上）也 skip（見[視窗大小影響縮放的路線](#視窗大小影響縮放的路線)）。
2. `submitter.acquireSlot()`：最多 3 幀在 GPU 上；滿了就 skip，不阻塞。
3. `submitter.textures(for:slot:)`：`SurfaceTextureCache<SourceTextures>` 以 IOSurfaceID 查表（LRU，與 overlay 共用同一個泛型實作），且同時檢查 `entry.surface === surface`；未命中時由 `SourceTextures.make` 依格式的平面配置把 IOSurface 的每個 plane 包成 `MTLTexture`（每平面的分量數與樣本位元組決定格式，如 8-bit 雙平面為 `r8`／`rg8`、10-bit 為 `r16`／`rg16`，三平面各為 `r8` 或 `r16`；單平面 luma 的 `CVPixelBuffer` 不是 planar，取整張為 plane 0），zero-copy；新 texture 加入 residency set，淘汰的在使用它的幀完成後移出（皆由 `SurfaceResidency` 處理）。`SourceTextures` 為固定容量（3 個平面）的值型別，不配置，每幀以暫存器回傳。`SurfaceResidency` 逐幀檢查各紋理是否為該幀 IOSurface 的 view，不是時計入 `DisplayCounters.surfaceMismatches`（見 [Zero-copy](../benchmark.md#zero-copy)）。Metal 4 不 retain 資源，slot 持有 `CVPixelBuffer` 到該幀 GPU 完成。回傳 `nil`（非 IOSurface-backed、不支援的格式）或格式與 `program.pixelFormat` 不符時 `abandon(slot)` 後 skip。
4. 有 overlay 且 plan 有 `overlay` 步驟時，`submitter.overlayTexture` 由 `SurfaceTextureCache<OverlayTexture>` 以 IOSurfaceID 查表，把 BGRA IOSurface 包成 `bgra8Unorm` texture（zero-copy），slot 持有 `CVPixelBuffer` 到該幀 GPU 完成。沒有 overlay 時，快取中 256 幀未用的紋理釋放，字幕關閉後 surface 回到 renderer 的 pool。
5. `submitter.begin(slot)` 取得 command buffer，`DisplayEncoder.encode` 寫入 slot 的 uniform 區段、設定 argument table 並編碼；建不出 compute encoder 時 `abandon(slot)` 後 skip。多 pass 時 slot 另持有 `DisplayResources`，同一幀只有 overlay 改變時只編碼 `redrawPasses`，由 `DisplayEncoder` 依它記住的 `OUTPUT` 之幀（`FrameKey`）判斷（見 [DisplayRuntime](#displayruntime)）。以下為單一 pass：
    - `program.uniforms(...)`：內容為 drawable 中的 destination、反轉 rotation／mirror 的 luma 座標仿射、chroma 尺寸比與 chroma location 偏移，以及 code scale（正規化樣本 → code value，由位元深度與對齊推得：8-bit 為 255，高位對齊的 10-bit 為 65535/64，低位對齊為 65535）；除 destination 外皆為正規化座標。仿射、tone mapping 與色彩調整的常數在建立 `DisplayProgram` 時算好，每幀只複製。co-sited 時偏移 `0.5 − 0.5/取樣比例` 個 chroma texel，4:4:4 為 0；4:2:2 只取 chroma location 的水平部分。
    - argument table：uniforms、各平面（plane `i` 綁在 `FLOW_TEXTURE_PLANE0 + i`）、drawable。有 overlay 時另寫 `OverlayUniforms`（`rect` 依 drawable 縮放、BT.709 → `Overlay.primaries` 的矩陣、`Overlay.hdrWhite`）並綁定紋理，改用含 overlay 的 pipeline。
    - compute pass：每個 drawable 像素一個 thread，destination 內取樣來源，外面寫黑色（即黑邊）；有 overlay 時再 blend。
6. `surface.willCommit`：`PresentationLog.record` 記錄 drawable 與 frame 的對應，掛 presented handler。
7. `submitter.commit(slot, drawable:, passes:, redraw:)`：commit residency（`PassMemory` 換了時加入 queue）→ `waitForDrawable` → commit → `signalDrawable` → `signalEvent` → `present()`。

### Shader

融合後的 kernel（`Modules/Metal/Shaders/Display.metal`），依 `FusedPass` 的欄位順序執行：

```mermaid
flowchart LR
    U["DisplayUniforms<br/>destination：輸出中的位置<br/>lumaX / lumaY：反轉 rotation、mirror<br/>chroma：尺寸比與 chroma location 偏移<br/>toneMap：BT.2390 常數<br/>adjust：彩度、對比、亮度、1/γ<br/>sample：code scale<br/>sigmoid：中心、斜率、offset、scale"] --> F["flow_display（kernel）<br/>算 luma / chroma 座標，destination 外寫黑色"]
    F --> S1["依 PLANES bilinear 取樣<br/>雙平面：plane0.r、plane1.rg<br/>三平面：plane0.r、plane1.r、plane2.r<br/>單平面 luma：plane0.r，CbCr 為中性<br/>= chromaUpsample + scale"]
    S1 --> S2["dequantize(code scale, bitDepth, range)<br/>ycbcrToRGB(matrix)<br/>= yuvToRGB"]
    S2 --> A["adjustColor／adjustHDRColor（只在 ADJUST）<br/>= colorAdjust"]
    A --> LI["linearize／sigmoidize／unsigmoidize／delinearize<br/>（只在 LINEARIZE 等）= 縮放光域"]
    LI --> T["toneMap → encode（只在 TONE_MAP、ENCODE）<br/>= toneMap、encode"]
    T --> B["blendOverlay（只在 OVERLAY）<br/>OverlayUniforms：rect、primaries、HDR 白<br/>= overlay"]
    B --> DI["orderedDither（只在 DITHER）<br/>= dither"]
    DI --> O["target.write(float4 RGB)"]
    FC["function constants<br/>PLANES / MATRIX / FULL_RANGE / BIT_DEPTH / TONE_MAP / ADJUST / OVERLAY /<br/>LINEARIZE / SIGMOIDIZE / UNSIGMOIDIZE / DELINEARIZE / ENCODE / DITHER"] -.-> F
```

### 閒置與停頓

- `VSyncControl` 啟停 vsync 與備援 timer。`render` 回傳 `deferred` 時留下 redraw，暫停中也在下個 vsync 重畫。每個 vsync 結尾，沒有待處理的 redraw、重試中的時鐘寫入與等待中的往前逐幀（見[逐幀](engine.md#逐幀)），且畫面已無事可做（當前 generation 已上屏、或影片已全部入列且 `FrameQueue` 為空、或尚無 pipeline 但已選出當前 generation 的幀）時：暫停中即 `stopVSync`；播放中只有 video drained（影片已全部入列、佇列已空、最後一幀已顯示滿 duration）才停，即 EOF。
- 暫停中 Subtitle 執行緒寫入已到期的 overlay 時，經 `RunLoopWakeup` 重新啟動 vsync 畫單幀（見[字幕](subtitles.md#overlay-佇列)）。
- vsync 停住（例如視窗被遮住）時，`VSyncControl` 的備援 timer 呼叫 `RenderLoop.catchUp` 依時鐘消耗到期的幀，避免 decoder 卡在 `highWater`；這些幀未繪製，計為隱藏幀（`framesHidden`），不計入丟幀（`framesDropped`）；暫停且已選出當前 generation 的幀、沒有等待中的往前逐幀，或 video drained 時停用 timer。

## 縮放

程式碼裡沒有任何縮放倍率。`scale` 步驟由兩件事實現：

1. **`DisplayUniforms.destination` = `plan.geometry.destination`**：drawable 一律是 `plan.output.size`；kernel 以像素中心換算 destination 內的 (u, v)，範圍外寫黑色。
2. **硬體 bilinear 取樣**：kernel 依 uniforms 算出每個像素對應的來源正規化座標，用 `filter::linear` 取樣各平面。

因此「來源多大 → 輸出多大」完全由 destination 大小決定；除 destination 外，uniforms 不隨視窗改變。destination 外的區域塗黑（letterbox）。

`destination` 的算法（`DisplayGraph.compile`）：

```text
displaySize = geometry.rotated(by: video.rotate).displaySize(for: source.size)  // geometry = StreamSpec.geometry
destination = letterbox(displaySize, in: outputSize)   // 保持比例、置中；尺寸四捨五入、原點捨去
outputSize  = Presenter.target.size                    // view 的實體像素；drawable 隨 plan 改為此尺寸
```

### 視窗大小影響縮放的路線

drawable 尺寸只跟 plan 走（[ADR 18](../architecture.md#架構決策)）：view 改變大小只更新 `target`，`layer.drawableSize` 由 `Presenter.apply` 隨新 plan 設定，pipeline 只畫進尺寸與格式都符合 `plan.output` 的 drawable。

```mermaid
sequenceDiagram
    participant W as NSWindow
    participant V as MetalVideoView (Main)
    participant P as MetalLayerPresenter (Main)
    participant B as PresenterBridge
    participant S as DisplayBinding (Main)
    participant R as RenderLoop (Flow.Render)
    participant G as GPU

    W->>V: 視窗縮放／fit(video:)／全螢幕<br/>VideoHostView autoresizing → setFrameSize、layout
    Note over V: 也會因 backing scale、換螢幕觸發
    V->>V: geometryDidChange<br/>pixels = convertToBacking(bounds).rounded
    V->>P: viewGeometryDidChange(pixelSize, scale, screen)
    P->>P: layer.contentsScale = scale<br/>update { target.size、refreshRateRange、headroom }（Mutex）
    Note over V: 新 drawable 畫好前，Core Animation 以 resizeAspect 顯示上一幀
    alt target 有變
        P->>B: displayTargetDidChange()
        B->>S: Task @MainActor { recompile() }
        opt FramePacing 算出的 FrameRateRange 與上次不同
            S->>R: perform { setFrameRateRange(range) }
        end
        S->>S: DisplayCompiler.compile<br/>DisplayGraphInput.outputSize = target.size
        S->>S: DisplayGraph.compile → letterbox → 新 destination
        alt plan 與上次相同（例如只有刷新率變了）
            S->>S: 不重建
        else plan 不同
            S->>S: Metal4DisplayConnection.makePipeline<br/>新 DisplayProgram(destination)，PSO 取快取
            S->>P: apply(plan.output)：layer.drawableSize = output.size
            S->>R: perform { setPipeline(new), requestRedraw() }
        end
    end
    R->>R: 下一個 vsync（暫停中 requestRedraw 會重啟 vsync 並重畫當前幀）
    R->>G: render：drawable 與 plan.output 相符才畫，否則 deferred、下個 vsync 再畫
```

- **不拉伸**：`apply` 在 main thread、新 pipeline 經 `renderThread.perform` 交給 Render 執行緒，兩者之間舊 pipeline 可能拿到新尺寸或新格式的 drawable；它 skip 並回傳 `deferred`，不以舊 destination 畫入，多 pass plan 亦然。
- **空檔**：視窗已改變大小、新 drawable 還沒上屏的一兩幀，Core Animation 把上一個 drawable 放進新的 bounds。`MetalVideoView` 設 `layerContentsPlacement = .scaleProportionallyToFit`（`contentsGravity` 為 `resizeAspect`），等比縮放、不變形：比例不變的縮放（`window.keep-aspect` 開啟時）結果正確；改變比例時最多差一兩幀的大小。
- **暫停時**：vsync 已停，由 `requestRedraw` 重啟並以新 plan 重畫當前幀；`deferred` 留下 redraw，直到畫出為止。
- **沒有 plan 時**（`target.size` 為 0）：`drawableSize` 維持上一個 plan 的，第一個 plan 之前為 0。

`window.keep-aspect` 開啟時 `PlayerWindowController` 設 `contentAspectRatio` 鎖住比例；關閉（預設）或沒有影像（`video.display-size` 為 `nil`）時不鎖比例，視窗可為任意大小，影片置中並補黑邊。

### 範例

1920×1080 影片：

| 情境 | drawable（`target.size`） | `destination` | 縮放 |
| --- | --- | --- | --- |
| 1280×720 pt 視窗，Retina 2x | 2560×1440 | (0, 0, 2560, 1440) | 放大 1.33x |
| 3024×1964 全螢幕 | 3024×1964 | (0, 131, 3024, 1701) | 放大 1.575x，黑邊上 131、下 132 px |
| 同上再 `video.rotate = 90` | 3024×1964 | (959, 0, 1105, 1964) | displaySize 變 1080×1920，放大 1.02x，黑邊左 959、右 960 px |

`video.rotate` 改變時重新發布 `video.display-size` 並 `recompileDisplay`；App 觀察 `video.display-size` 呼叫 `fit(video:)`：`window.keep-aspect` 開啟時視窗以動畫改為旋轉後的比例（全螢幕時只改鎖定的比例），關閉時視窗不變、只重算黑邊。

### 不會影響縮放的變化

- 只有刷新率改變（換螢幕）：`DisplayGraphInput` 不含刷新率，plan 相同，不重建 pipeline；`refreshRateRange` 變化只重新計算 `FrameRateRange`，有變才在 Flow.Render 重設。
