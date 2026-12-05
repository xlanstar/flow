# 播放引擎

> 執行緒與分級、核心協定、解碼策略、zero-copy、時鐘與 A/V 同步、狀態機與 Seek、Presenter、縮圖。總覽見 [`architecture.md`](../architecture.md)。

## 執行緒模型

執行緒由 `FlowEngine` 建立與擁有；模組方法只在下表指定的執行緒被呼叫。

| 執行緒（名稱）                      | QoS／優先權                           | 職責                                                                                                   |
| ----------------------------------- | ------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| Demux（`Flow.Demux`）               | userInitiated                         | `DemuxWorker`：經 `PacketSource` 呼叫 `Demuxer.readPacket`，由 `PacketRouter` 寫入各軌的 `PacketQueue` |
| Video decode（`Flow.VideoDecode`）  | userInitiated                         | 呼叫 `VideoDecoder.decode`；VT 等非同步解碼器由其 callback 寫入 `FrameSink`                            |
| Audio decode（`Flow.AudioDecode`）  | userInteractive                       | 解碼並重取樣到輸出格式，經 `PCMSink` 寫入 `PCMBuffer`；限制峰值（見[音訊圖](audio.md#音訊圖)）並量測響度（見[響度正規化](audio.md#響度正規化)） |
| Audio render（Core Audio IO 執行緒） | 即時                                  | `AudioOutput` 向核心的 `AudioRenderSource` 拉樣本；核心讀 `PCMBuffer`（`display-resample` 時經 `PCMResampler` 微調速度）、套用音量與響度增益，把聽到的時間交給 `SyncController`，**禁止上鎖與配置記憶體** |
| Subtitle（`Flow.Subtitle`）         | userInitiated                         | 只在啟用字幕軌時建立：呼叫 `SubtitleDecoder.decode`，依事件與時鐘預先呼叫 `SubtitleRenderer.render`，寫入 overlay 佇列（見[字幕](subtitles.md#subtitle-執行緒)） |
| Render（`Flow.Render`）             | userInteractive，`CAMetalDisplayLink` | 選幀與 overlay、呼叫 `DisplayPipeline.render`；無音訊驅動時啟動停住的時鐘                              |
| Audio control（`Flow.AudioControl`） | userInitiated，序列 `DispatchQueue`    | 控制平面：呼叫 `AudioOutput` 的 `start`、`stop`、`updateFormat`（見下方「音訊裝置控制」）      |
| Thumbnail（`Flow.Thumbnail`）       | utility，序列 `DispatchQueue`          | 縮圖 pipeline 的讀檔、解碼與繪製（見[縮圖](#縮圖)）；不屬資料平面，可阻塞                          |
| Frame Graph（Swift task）            | userInitiated                         | 只在有 Frame Graph 時：依 PTS 順序 pull 各段，經落點寫入 `FrameQueue`；不屬熱路徑，可使用 Swift Concurrency；`makeSegment` 與段的 `reset` 在 GCD global queue（見 [Frame Graph](rendering.md#frame-graph)） |

資料平面元件之間以核心提供的**單一生產者／單一消費者 lock-free ring buffer** 溝通。跨平面不用事件串流：資料平面把各世代的進度（首幀入列、全部入列、已顯示、已播完）寫入 `PlaybackAtomics` 的原子欄位，控制平面的 `PlaybackMonitor` 只在載入、seek、[逐幀](#逐幀)等待或播放中輪詢（`MediaPipeline.progress()` 一次讀出當前世代的進度），不寫時鐘；致命錯誤、解碼器重設、音訊輸出的格式變更與字幕解碼錯誤以 `Task { @MainActor }` 回報控制平面（只在 `PlayerSession.request(for:route:ticket:)` 交給 `PipelineRequest.onEvent` 的 closure 建立；各元件出錯後停止處理，每次只回報一次；重設後該世代不再解碼），顯示目標變化經 `PresenterBridge` 以 `Task { @MainActor }` 回呼；統計為原子計數器（`PlaybackStatistics`）。

控制平面在 main actor（音訊裝置啟停除外，見下方「音訊裝置控制」），各元件單一擁有者：

| 元件 | 職責 |
| --- | --- |
| `PlayerSession` | Command／Property 對應到狀態機與錯誤處理；組合下列元件 |
| `LoadCoordinator` | `load` 的階段（opening、building、binding、loaded），較新的 `load` 或 `stop` 在任一階段取代它，opening、building 中被取代時取消其媒體（見[中斷](#中斷)）；資料平面的回報依建立 pipeline 的 load 轉送，建立與綁定顯示期間暫存到載入完成；`load` 先等進行中的 attach，building 先以 `DisplayOutput.prepare` 決定 presenter 與 runtime |
| `PipelineEventPolicy` | 資料平面回報的處理：demuxer 錯誤使播放失敗，解碼器錯誤換用下一個、重設沿用，音訊輸出格式變更重建音訊解碼器，passthrough 的條件改變時換音訊輸出（見 [Passthrough](audio.md#passthrough)），之後重新解碼；字幕解碼錯誤關閉字幕、不重新解碼（見[解碼策略](#解碼策略)） |
| `MediaPipelineBuilder` | 在背景開啟媒體、選軌，建立佇列與元件；縮圖共用開啟與選軌 |
| `MediaPipeline` | 一個媒體的 generation、時鐘與播放控制：seek、播放與暫停、速率與音量、進度快照 |
| `SyncController` | 一個媒體的 `PlaybackClock` 的唯一寫入者：控制平面停住、暫停、改速率，各世代的 `ClockDriver` 起播與推進（見[時鐘與 A/V 同步](#時鐘與-av-同步)） |
| `DemuxStage`、`VideoTrackPlayback`、`AudioTrackPlayback`、`SubtitlePlayback` | 各擁有一條資料平面執行緒與其 worker，以 `PipelineStage`（`start`、`requestStop`、`join`）由 `MediaPipeline` 啟動與停止；各軌另擁有格式、已試過的元件（`ComponentSelector`）與換用，音訊另擁有輸出；有 Frame Graph 時 `VideoTrackPlayback` 另擁有 `FrameGraphStage`（以 task 代替執行緒），`render.frame-nodes` 改變時由 `VideoPathFactory` 換用路徑 |
| `PipelineCommandQueue` | 一個媒體的解碼器換用、音訊格式變更、音訊輸出更換、字幕切換與 Frame Graph 的重建，一次一個依序執行 |
| `DisplayOutput`、`DisplayBinding` | Render 執行緒、presenter 與 runtime 的配對（`DisplayRoute`），各媒體的 `RenderLoop`、Display Graph（見[渲染](rendering.md#執行緒與元件)） |
| `PlaybackMonitor` | 輪詢進度快照，以 `RestartTracker` 依進度與時間判定起播（`playbackRestart`）與 EOF，`load`、`seek` 的 signpost 到起播為止；起播、EOF 與位置由觀察者處理，往前逐幀等待中也輪詢以發布位置 |

main actor 與 cooperative pool 不得阻塞於 I/O 或 IPC：會阻塞的模組呼叫（開啟來源與 demuxer、元件的 `make`、`support` 查詢）以 `offPool` 在 GCD global queue 執行；cooperative pool 每核只有一條執行緒，少核的機器上幾個呼叫阻塞就沒有 task 能執行。`AudioOutput` 的啟停見下。

**音訊裝置控制**：`AudioOutput` 的 `start`、`stop`、`updateFormat` 會阻塞於裝置 IPC（藍牙耳機 `start` 150–310 ms），由 `AudioOutputControl` 在 `Flow.AudioControl` 一次一個呼叫。不用 actor：阻塞會佔住 cooperative pool。

- 控制平面只寫期望狀態（是否播放、是否因換格式保持停止）並立即返回；佇列每次依最新期望調整裝置，慢的 `start` 期間連按播放／暫停最多再多一次轉換。`start` 失敗時等下一次請求再試。
- `SyncController` 在控制平面同步更新 `playing` 與時鐘：暫停時 renderer 已輸出靜音、不動時鐘，裝置晚點停止只延後釋放 IO 資源；播放時時鐘本由首批音訊啟動。
- `setRate`、`flush` 由 main actor 直接呼叫，與讀 `format` 同樣不等啟停。
- 換格式時輸出保持停止，直到 renderer 換上新格式的 ring；卸載 pipeline 前等裝置停止。

### 批次喚醒

佇列到高水位後，生產端睡到消費端把它降到低水位，才一次補回高水位（`EngineConfiguration` 的 `videoFrameLowWater`、`packetLowWater`、`audioLowWater`、`overlayLowWater`）。各執行緒與 `VTDecoderXPCService` 因此每批醒一次，而非每幀或每個 packet 一次。

- 佇列決定何時喚醒誰：`PacketQueue`、`FrameQueue`、`OverlayQueue` 與 `PCMBuffer` 的標記都是 `WakingRing`（`SPSCRing` 加兩端的 `Wakeup`），`PCMBuffer` 的樣本依同一規則（`RefillWakeup`）：
    - push 使 ring 由空轉為非空時喚醒消費端；由 display link 或音訊回呼驅動的 Render、Audio render 執行緒不需喚醒（`NoWakeup`，泛型參數，push 不多做任何事）。
    - 取出後剩餘量 ≤ 低水位時喚醒生產端。生產端在佇列滿時等待者（`PacketQueue`、`PCMBuffer` 的標記）取出前已滿也喚醒：Demux 執行緒在任一軌的 ring 滿時等待，一有空位就繼續讀，另一軌不因交錯差而耗盡；其餘佇列滿了只是一批結束，仍等到低水位。
- 有 Frame Graph 時 Video decode 執行緒寫入根佇列（`RootFrameQueue`），第一段取到低水位時喚醒它；寫入 `FrameQueue` 的是 Frame Graph 的 task，它補到預讀深度，Render 執行緒取到預讀深度減一批（`videoFrameHighWater − videoFrameLowWater`）時以 `TaskWakeup` resume 它、不喚醒 Video decode 執行緒；播放中加入第一個或移除最後一個節點時，`FrameQueue` 隨之切換喚醒的對象（見 [Frame Graph](rendering.md#frame-graph)）。
- 其他喚醒：`VideoFrameSink` 丟棄舊世代的幀、`SeekLandingFilter` 暫存落點前的幀（exact seek 與[逐幀](#逐幀)）時喚醒 Video decode 執行緒，`framesInFlightDidDecrease` 只在 `FrameQueue` ≤ 低水位時喚醒（重排序暫留的幀不白醒）；Render 執行緒依顯示時間（`refillAt`）喚醒 Subtitle 執行緒，Subtitle 執行緒以 `RunLoopWakeup` 喚醒暫停中的 Render 執行緒（見[字幕](subtitles.md#overlay-佇列)）。
- 生產端只決定要不要補：Video decode、Audio decode 的遲滯由 `Refill` 實作，只由生產端執行緒讀寫；Demux 執行緒補到 `packetReadahead`，Subtitle 執行緒繪製到 `overlayLookahead` 或佇列滿。
- 消耗 packet 的 Video decode、Audio decode、Subtitle 執行緒共用 `PacketConsumerLoop`（以各自的 stage 為泛型參數）：停止與暫停、等待、世代同步、丟棄舊世代的 packet（stage 不接收 packet 時也丟棄排在前面的，如暫停的 Audio decode，否則 seek 後 ring 滿了會使 Demux 執行緒停止）、失敗只回報一次，之後 stage 仍接受的 packet 取出即丟（Audio decode、Subtitle 如此，不卡住 Demux）；stage 決定何時取 packet、如何解碼，以及 packet 以外的工作（寫入結束標記、預先繪製字幕）。
- `PlayerSession` 建立時以 `EngineConfiguration.violations` 驗證水位；`MediaPipelineBuilder` 與 `SubtitleSetup` 把它們交給佇列，字幕的 packet ring 低水位為 0。

### 幀數預算

`FrameQueue` 的容量與解碼器 surface 的上限由核心（`VideoFrameBudget`）統一計算，解碼器只加上自己內部的需求。預算分成兩部分：最後一個佇列到顯示（`display`）決定 `FrameQueue` 的容量；解碼器到第一個佇列（`decoderHeldFrames`）是從第一個佇列起持有的幀，即交給解碼器的 `heldFrames`。沒有 Frame Graph 時解碼器直接寫入 `FrameQueue`，第一個與最後一個佇列都是它，故 `decoderHeldFrames` 等於 `display` 從佇列起持有的幀。

- **解碼延遲**：`VideoDecoder.outputDelay` 是呼叫返回後、`framesInFlight` 之外仍暫留的幀數上限（重排序、frame thread），之後任一次 `decode` 或 `drain` 都可能一次送出；make 後固定，上限為 `VideoDecoderLimits.maxOutputDelay`（24：H.264／HEVC 重排序 16 加 frame thread 8），超過者視同建立失敗、改用下一個。VideoToolbox 為 `FrameReorder` 的 reorder depth；軟解為 frame thread 數減 1 加編碼的重排序上限。
- **佇列**：呼叫前佇列低於高水位，一次呼叫最多送出一幀加全部暫留的幀，落點（`SeekLandingFilter`）另暫存一幀，故 `FrameQueue` 最多 `videoFrameHighWater + maxOutputDelay + 1` 幀，容量取不小於它的 2 的冪（預設 32 格），任何突發都不溢出（`framesOverflowed` 僅為防呆）。以上限而非當下解碼器的延遲計算：佇列在載入時建立、由 Render 執行緒讀取，換用的解碼器延遲可能較長。
- **不分批送出**：解碼中的一次呼叫同樣可能送出全部暫留的幀（如 IDR 結束前一個 epoch 的重排序、HEVC 的 bumping），`drain` 分批只解決 EOF；逐幀背壓則須每個解碼器暫存推不出的幀。佇列格只是 `VideoFrame`，surface 本就由解碼器或佇列持有，加大容量不多佔像素記憶體。
- **Surface**：`VideoDecoderFactory.make` 的 `heldFrames`（`decoderHeldFrames`）是核心同時持有的幀：佇列的上述上限、runtime 的 `maxFramesInFlight`（GPU 未完成，`FlowMetal` 為 3）與顯示中的一幀；縮圖為 `ThumbnailSink` 的 4 格。有固定 pool 的解碼器以它加自己的參考幀與解碼中的幀為上限（見[軟解](#解碼策略)）；VideoToolbox 自管 pool，不使用它，`VideoDecoder.usesHeldFrames` 為 `false`。
- **Frame Graph**：第一個佇列是根佇列（`videoFrameHighWater + maxOutputDelay` 幀，容量取 2 的冪）；`FrameQueue` 由 Frame Graph 的 task 每次寫入一幀，至多預讀 `maxPrereadFrames`（63）幀加落點暫存的一幀，載入時即取兩種寫入者所需較大的容量（預設 64 格，格中只是 `VideoFrame`），之後加入節點也不重建。`VideoFrameBudget` 自最後一段往前逐段推算各段的 `maxHeldFrames`：最後一段為上述 64 幀加 `maxFramesInFlight` 與顯示中的一幀（pool 的上限，實際持有的幀由預讀深度決定，見 [Frame Graph](rendering.md#frame-graph)），其他段為下一段的上限、`heldInputFrames` 與其 `next()` 中的一幀之和（段可把輸入幀直接當輸出）；`decoderHeldFrames` 為根佇列加第一段的上述和；`render.frame-nodes` 或顯示 runtime 改變後它大於目前解碼器的 `heldFrames`、且解碼器的 `usesHeldFrames` 為 `true` 時換用解碼器。

### 執行緒分級

資料平面一律跑在 `Thread` 或系統執行緒（Core Audio IO、display link），彼此以 [SPSC ring buffer](#spsc-ring-buffer) 溝通，不用 Swift Concurrency 與 GCD（[ADR 6](../architecture.md#架構決策)）。限制依執行緒分級；規則與量測衝突時以量測為準並更新本節。

| 分級   | 執行緒                            | 理由                                                                 |
| ------ | --------------------------------- | -------------------------------------------------------------------- |
| 硬即時 | Audio render                      | 錯過期限即爆音                                                       |
| 軟即時 | Render                            | 每個 vsync 預算固定，錯過即丟幀                                      |
| 吞吐   | Demux、Video decode、Audio decode、Subtitle | 佇列深度吸收延遲；FFmpeg、VideoToolbox 每次呼叫內部都會配置、上鎖與阻塞 |

| 行為                               | 硬即時                          | 軟即時                                | 吞吐                                              |
| ---------------------------------- | ------------------------------- | ------------------------------------- | ------------------------------------------------- |
| `await`、`Task {}`、GCD            | 禁止                            | 禁止                                  | 禁止；例外：致命錯誤與解碼器重設的回報（見[執行緒模型](#執行緒模型)） |
| Flow 程式碼上鎖                    | 禁止                            | 禁止                                  | 禁止                                              |
| Flow 程式碼配置記憶體              | 禁止                            | 禁止                                  | 避免；能預先配置的都預先配置                      |
| 內部會配置或上鎖的函式庫、系統 API | 禁止                            | 允許（Metal、CoreVideo）              | 允許（FFmpeg、VideoToolbox、CoreMedia）           |
| 阻塞（I/O、IPC、等待）             | 禁止                            | 禁止，含等 GPU 完成與 `nextDrawable`  | 允許，但控制平面須能中斷（見[中斷](#中斷)）        |
| Log 與 signpost                    | 禁止，含 signpost               | `Logger`、`FlowSignpost.begin`／`end` | `Logger`、`FlowSignpost.begin`／`end`             |
| 釋放物件的最後一個參照             | 禁止（觸發 `deinit`／`free`）   | C 函式庫物件禁止；CoreVideo 物件允許  | 允許                                              |

- 規則適用於生命週期的處理階段（`readPacket`、`decode`、`render` 等）；Flow 擁有的物件在建立時（`Factory.make` 或 `init`）配置。
- Audio render 執行緒不持有參照：`AudioSourceProxy` 以不保活的參照讀 renderer，擁有權在控制平面，只在輸出停止時換用（`OutputStopped`）。Render 執行緒釋放換下的 `VideoFrame` 與 `OverlayFrame`（`CVPixelBuffer` 回到解碼器或 renderer 的 pool），`DisplayPipeline` 也在此換新或解除綁定時釋放（見[生命週期契約](#核心協定)）。
- Callback 依所在執行緒分級，且一律不得阻塞：VideoToolbox output callback 阻塞會卡住解碼器。
- 各執行緒的細則見[解碼策略](#解碼策略)、[Render 執行緒](rendering.md#執行緒與元件)、[Audio render](audio.md#render)、[C 函式庫](packages.md#c-函式庫)。

**常見違規**（硬即時、軟即時禁止，吞吐避免）：

| 寫法                                                       | 原因                      | 改用                                     |
| ---------------------------------------------------------- | ------------------------- | ---------------------------------------- |
| `Mutex`、`NSLock`、`os_unfair_lock`、切到 `@MainActor`     | 優先權反轉                | `Atomic` + SPSC ring buffer              |
| 建立 class 實例、捕捉變數的 escaping closure               | 堆積配置                  | 在 `Factory.make` 或 `init` 預先配置並重用 |
| `Array`／`Data`／`String` 成長、字串插值、寫入共享 `Array` | 配置或 copy-on-write 複製 | 預先配置的 `UnsafeMutableBufferPointer`  |
| 超過 3 個 word 的值存入 `any P`                            | existential box 配置      | 具體型別或泛型                           |
| 以 throw 表達 EAGAIN、EOF 等正常狀態                       | 配置 error 實例           | 回傳值；只對錯誤 throw                   |
| `print`、`String(format:)`                                 | 配置與 I/O                | `Logger`、`FlowSignpost`                 |

**驗證**（Instruments）：

- Allocations 依執行緒篩選：穩態播放時 Audio render 執行緒完全不配置，Render 執行緒沒有來自 Flow 程式碼的配置；吞吐執行緒每個 packet 的配置次數對照 baseline 保持穩定（自動量測見[記憶體](../benchmark.md#記憶體)）。
- System Trace：Audio render callback 無上鎖與阻塞，Render 執行緒無阻塞與優先權反轉；吞吐執行緒的阻塞只來自 I/O 或函式庫，且可中斷。

#### 中斷

讀取可能卡在 I/O（如網路斷線），停止與換檔不能等它返回。`MediaSource.cancel()` 與 `Demuxer.cancel()` 可在任何執行緒呼叫，使進行中的 `connect`、`read`、`readPacket`、`seek` 盡快返回、之後的呼叫一律拋錯，且不可復原；預設不做任何事，供不會長時間阻塞者使用。兩者都取消時先取消 demuxer：來源中斷的讀取才不會被當成串流結尾。

- **開啟來源**：分兩階段。`MediaSourceFactory.open` 不做會卡住的 I/O（如網路請求），核心（`SchemeMediaOpener`）先把來源交給該次的 `MediaCancellation`，再呼叫 `MediaSource.connect()`：卡住的 I/O 從這裡開始，取消即返回；`connect` 失敗時換下一個 factory。`isSeekable`、`length` 在 `connect` 之後才有效；不需連線的來源（`FileSource`）沿用預設、不做任何事。

- **另開的來源**：demuxer 經 `MediaOpener` 開啟的來源（如 HLS 的 playlist 與 segment）由核心的 `SchemeMediaOpener` 連線。`MediaOpener.cancel()` 中斷連線中的來源、取消它開啟且仍在使用的來源（弱參照），之後的開啟拋 `CancellationError`，demuxer 即如同被取消。demuxer 建立期間（`make`）由載入或縮圖的 `MediaCancellation` 取消它，之後由 demuxer 的 `cancel()` 呼叫。
- **Demux**：`DemuxWorker` 分為 `PacketSource`（demuxer 與其來源）與 `PacketRouter`（軌道到 ring、結束標記、字幕槽、重讀的過濾）；`DemuxStage.requestStop` 取消 `PacketSource`，之後讀取拋出的錯誤不回報。
- **載入**：`OpenedMedia` 保留來源與 demuxer；每次 `load` 的 `MediaCancellation` 記下正在開啟（含連線中）的來源、交給 demuxer 的 `MediaOpener` 與 demuxer（在取消之後才加入者立即取消），opening、building 中被較新的 `load` 或 `stop` 取代時取消；建好的 pipeline 改由 `requestStop` 取消。
- **縮圖**：`ThumbnailWorker.cancel()` 取消其來源（含連線中）、`MediaOpener` 與 demuxer，釋放 worker 前呼叫。
- **實作**：`FFmpegDemuxer` 設 `AVIOInterruptCB`，`MediaSourceIO` 在每次讀取前檢查，取消後 libavformat 回報的結尾改拋錯；`FileSource` 進行中的 `pread` 無法中斷，之後的讀取拋錯。

### SPSC ring buffer

`SPSCRing`（`FlowModuleAPI`）：

- 容量在 `init` 固定為 2 的冪，並預先配置儲存空間。
- 每個 ring 恰有一個生產者執行緒與一個消費者執行緒。
- 生產者寫入元素後以 `.releasing` store tail，消費者以 `.acquiring` load tail；head 反之。
- Seek 後由消費端依 `generation` 丟棄過期項目，不在鎖下清空（見[狀態機與 Seek](#狀態機與-seek)）。世代以 `Generation` 比較新舊，跨越 `UInt32` 回繞仍正確；各世代的進度（首幀入列、已顯示等）以 `GenerationFlag` 記為所屬的世代，seek 後不需重設。
- 只需最新值的指令（Demux 的 seek 與字幕路線、Subtitle 執行緒的 `OverlayTarget`、`OffscreenPresenter` 的目標）改用 `LatestMailbox`（`FlowModuleAPI`）：triple buffer，新值取代尚未取走的舊值，兩端不等待、不配置；連續拖動不會因佇列滿而遺失最新的 seek。

## 核心協定

定義於 `FlowModuleAPI`；實作以 factory 註冊，由 `FlowEngine` 選擇與建立。

```swift
public protocol MediaSource: Sendable {
    var url: URL { get }
    var isSeekable: Bool { get }   // connect 之後有效
    var length: Int64? { get }     // connect 之後有效
    /// 控制平面，讀取前一次；會卡住的 I/O（如網路請求）從這裡開始，見「中斷」
    func connect() throws
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int
    /// 任何執行緒；見「中斷」
    func cancel()
}

public protocol DemuxerFactory: Sendable {
    var id: String { get }
    func probe(_ source: any MediaSource) -> ProbeScore   // .unsupported 表示不支援
    /// `opener` 供需另開 URL 的 demuxer 使用
    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer
}

/// 核心實作；依 URL scheme 選用已註冊的 `MediaSourceFactory`，回傳已 connect 的來源
public protocol MediaOpener: Sendable {
    func open(_ url: URL) throws -> any MediaSource   // 可在 Demux 執行緒阻塞於 I/O
    /// 任何執行緒；見「中斷」
    func cancel()
}

public protocol Demuxer: AnyObject {
    var tracks: [Track] { get }
    /// 內嵌檔案（字幕字型）；make 後固定，預設為空
    var attachments: [Attachment] { get }
    /// make 後固定，預設為 true；直播或來源不可 seek 時為 false，見「狀態機與 Seek」
    var isSeekable: Bool { get }
    /// 第一次 readPacket 前呼叫；切換字幕軌時在 Demux 執行緒再次呼叫，新啟用的軌自下一次 seek 起送出 packet
    func setEnabledTracks(_ indices: Set<Int>)
    func readPacket() throws -> Packet?            // nil = EOF
    func seek(to time: MediaTime, mode: SeekMode) throws
    /// 任何執行緒；見「中斷」
    func cancel()
}

/// accepting：顯示端能取樣的排列（見「解碼策略」的格式協商）
public protocol VideoDecoderFactory: Sendable {
    var id: String { get }
    /// .hardware / .software / .none(reason:)；能輸出的排列都不在 accepting 內時為 .none
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport
    /// 解出的幀寫入 `sink`；佇列由核心擁有。outputFormat 為 accepting 中解碼器偏好的排列；heldFrames 見「幀數預算」
    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
    /// 縮圖用，可降低優先權；預設同 make
    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
}

public protocol VideoDecoder: AnyObject {
    /// 每幀的像素格式；make 後固定，讓 Display Graph 在首幀前編譯
    var outputFormat: VideoPixelFormat { get }
    /// 解碼器內部把原生排列轉成 outputFormat 時為 false；make 後固定，列於統計
    var outputIsNative: Bool { get }
    /// 非同步解碼器已收下、尚未產出的 packet 數；核心計入佇列高水位（同步解碼器為 0）
    var framesInFlight: Int { get }
    /// 呼叫返回後另外暫留的幀數上限（重排序、frame thread）；make 後固定，見「幀數預算」
    var outputDelay: Int { get }
    /// pool 是否以 make 的 heldFrames 為上限；自管 pool（VideoToolbox）為 false，核心持有的幀變多時不換用它；預設 true
    var usesHeldFrames: Bool { get }
    func decode(_ packet: Packet) throws
    /// EOF 時送出內部剩餘幀（如重排序中的 B 幀）
    func drain() throws
    func flush()
}

/// 核心實作，不阻塞；背壓由 `FlowEngine` 暫停呼叫 `decode` 達成。不持有解碼器，解碼器可強參照 sink
public protocol FrameSink: AnyObject, Sendable {
    /// Video decode 執行緒或解碼器 callback 呼叫，一次一個；依 PTS 遞增寫入
    func push(_ frame: VideoFrame)
    /// 解碼器 callback 中 framesInFlight 減少但未 push（丟棄、失敗或暫留的幀）時呼叫，讓核心恢復解碼；多呼叫無害
    func framesInFlightDidDecrease()
}

// CVPixelBuffer 非 Sendable；建立後唯讀故安全。CoreVideo 標註 Sendable 後移除 @unchecked
public struct VideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer   // 一律 IOSurface-backed
    public let pts: MediaTime
    public let duration: MediaTime
    public let color: ColorInfo             // primaries / transfer / matrix / range / chroma location
    public let geometry: FrameGeometry      // 旋轉（90° 倍數）、鏡像、像素長寬比
    public let generation: UInt32           // seek 世代，用來丟棄過期幀
    public let fields: FrameFields          // 場序、重複的場數；預設逐行
}
```

`MediaSource`、`AudioDecoder`、`SubtitleDecoder`、`SubtitleRenderer`（見[字幕](subtitles.md)）、`AudioOutput`、`Presenter` 同樣採 factory + 實例協定；`AudioDecoder` 寫入核心的 `PCMSink`，規則同 `FrameSink`。`Presenter` 與 `DisplayRuntime` 由核心成對選擇（見 [Runtime 介面](rendering.md#runtime-介面)）。

- **編碼**：`CodecID` 是開放的字串型別，不依賴函式庫，但沿用它的命名慣例：名稱為 FFmpeg 的 codec descriptor 名稱（`ffprobe -codecs`），常用編碼另有常數（[ADR 26](../architecture.md#架構決策)）。Demuxer 無損傳遞編碼識別，沒有常數的編碼也保留名稱；無法辨識時為 `.unknown`，沒有解碼器支援。`codecTag` 為容器的 fourcc（FFmpeg 的 `codec_tag`），沒有時為 `nil`。`FlowFFmpeg` 以名稱與 `AVCodecID` 互轉，不維護對應表。
- **色度格式**：`VideoFormat.chromaFormat`（`ChromaFormat`）如實描述來源，可表達單色、4:1:1、4:4:0；讀不到或非 Y'CbCr（RGB、調色盤）時為 `nil`；H.264／HEVC 以 identity matrix 的 4:4:4 編碼 RGB，demuxer 同樣標為 `nil`，`VideoFormat.isRGB` 即 identity matrix 且為 `nil`。`chromaBitDepth` 另記 chroma 位元深度（H.264／HEVC 可與 luma 不同），單色時為 `nil`。兩者決定幀排列，不設預設值；依規範推得的值是事實（如 H.264 非 High profile 為 4:2:0 8-bit，§7.4.2.1.1）。幀排列另以 `ChromaSubsampling`（420／422／444）描述，`ChromaSubsampling.init?(ChromaFormat)` 只對能排成雙平面的來源成功（[ADR 20](../architecture.md#架構決策)）。
- **重排序深度**：`VideoFormat.reorderDepth` 為解碼順序在前、顯示順序在後的最多幀數，由 demuxer 取自設定記錄的 SPS：H.264 為 `max_num_reorder_frames`（缺少時依 profile、POC type 與 level 推得），HEVC 為最高 sub-layer 的 `sps_max_num_reorder_pics`，多個 SPS 取最大；讀不到或編碼沒有時為 `nil`。
- **聲道排列**：`AudioFormat.channelLayout`（`ChannelLayout`，不依賴函式庫）如實描述來源：`.positions` 為各聲道的位置，聲道依位元順序排列（位元同 FFmpeg 的 `AVChannel`，前 18 個即 WAVEFORMATEXTENSIBLE 的 `dwChannelMask`）；位置未知或不依位元順序（如 ambisonics）時為 `.unknown(count:)`，只記聲道數。`blockAlign` 為編碼區塊的位元組數（FFmpeg 的 `block_align`：PCM 的一幀、ADPCM／WMA 的一個 block），容器沒有時為 `nil`。解碼後的排列是 `PCMFormat`。
- **設定記錄**：`VideoFormat.extradata` 為 ISO BMFF 的設定記錄（avcC、hvcC；VP9 為 `vpcC` box 的內容，含 version 與 flags），Matroska 的 CodecPrivate 即此記錄；容器沒有時由 demuxer 合成（如 VP9，與 MPEG-TS、AVI 的 H.264／HEVC，見 [FFmpeg](modules.md#ffmpeg)）；ProRes 沒有設定記錄。
- **Packet**：`bytes` 由 `owner`（`Sendable`）保活；解碼器可持有 `owner` 到 `decode` 之後，在任何執行緒釋放（VideoToolbox 在自己的執行緒）。`padding` 為 `bytes` 之後可讀的零位元組數。容器的修剪由 demuxer 對應到契約欄位，解碼器照做：`isDiscardable` 只解碼供參考、不輸出；`trim` 為音訊開頭與結尾要丟的樣本數（如 AAC priming）。解碼器的輸出只依契約欄位，不依 `owner` 的型別（見 [C 函式庫](packages.md#c-函式庫)）。
- **場序**：`VideoFormat.fieldOrder`（`FieldOrder`：逐行、上場先、下場先）取自容器（MOV `fiel`、Matroska FieldOrder；儲存與顯示順序相反的 TB、BT 各家寫法不一，視為未宣告）；沒有時 H.264（每個 SPS 皆 `frame_mbs_only_flag`）、HEVC（`general_progressive_source_flag`）、MPEG-2（`progressive_sequence`）與 VP8、VP9、AV1 為逐行，其餘為 `nil`。每幀的 `VideoFrame.fields`（`FrameFields`）由解碼器填入：`order` 為該幀的場序，宣告逐行的串流一律逐行；`repeatedFields` 為兩場之外多顯示的場數（同 FFmpeg 的 `repeat_pict`），幀長已含它們。`FlowFFmpeg` 取自 libavcodec，`FlowVideoToolbox` 取自 H.264 parser（`pic_struct`、場的 POC）與 ProRes 幀標頭；HEVC 的場各自成畫面，與 `FlowDav1d`、外部模組的幀同為逐行；Frame Graph 的段沿用輸入幀的值。
- **Soft telecine**：逐行的幀每隔一幀多顯示一場，保留容器的 3:2 時間。`VideoFormat.frameRate` 為解出的幀的平均（影片的 24000/1001），`VideoFormat.timeGrid` 為幀落在其上的格線（場率 60000/1001），其他串流沒有；`StreamSpec` 帶著它，`StreamSpec.pacingRate`（`timeGrid`，沒有時 `frameRate`）決定刷新率（見[時鐘與 A/V 同步](#時鐘與-av-同步)），60 Hz 與 120 Hz 螢幕上每幀都依其場數以 3:2 顯示。Frame Graph 的段保持幀率時沿用輸入的 `timeGrid`，重定時的段沒有。`FlowFFmpeg` 由前 8 幀的長度判斷：H.264 有 `pic_struct_present_flag`（場率為 VUI 的 `time_scale ÷ num_units_in_tick`）或 MPEG-2 不是 `progressive_sequence`（場率為序列標頭幀率的兩倍），且每幀為 3 或 2 場、兩者數量相差至多一；長度取自 MP4、MOV 的索引，MPEG-TS 則開檔時多讀這幾幀。Matroska 的索引只有關鍵幀，不判斷。
- **顯示幾何**：`FrameGeometry` 由 demuxer 自容器（MP4 display matrix；Matroska 的 DisplayWidth／DisplayHeight 與 projection）或碼流（SAR）取得，存於軌道層級的 `VideoFormat.geometry`，解碼器複製到每幀；像素保持儲存方向，由 Display Graph 的 `scale` 依 `VideoFormat.geometry` 套用（見[內建步驟](rendering.md#內建步驟)）。

**生命週期契約**：

| 階段  | 方法                                | 執行緒                                                 | 規則                                                   |
| ----- | ----------------------------------- | ------------------------------------------------------ | ------------------------------------------------------ |
| 建立  | `Factory.make`                      | 控制平面：GCD global queue（`offPool`，由 `MediaPipelineBuilder.build` 等待，影片解碼器與音訊元件並行；解碼失敗後換用的解碼器亦同）；`PresenterFactory.make`、`DisplayRuntime.connect` 在 main actor | 同步，可阻塞、配置記憶體、拋錯；失敗時 `FlowEngine` 換下一個實作 |
| 準備  | `DisplayRuntime.preparePipeline` | 背景 task（`@concurrent`，非 main actor、非 Render 執行緒），每個 binding 一次一個；`isPipelinePrepared` 在 main actor | 可配置、可等編譯，不得碰 connection 與 presenter；失敗留給 `makePipeline` 拋出；`unbind` 取消後不再套用（見[編譯](rendering.md#編譯)） |
| 處理  | `readPacket`、`decode`、`render` 等 | 資料平面（見[執行緒模型](#執行緒模型)）                | 不得 await；上鎖、配置記憶體、阻塞依[執行緒分級](#執行緒分級)限制 |
| 啟停  | `AudioOutput` 的 `start`、`stop`、`updateFormat` | `Flow.AudioControl`（見[執行緒模型](#執行緒模型)） | 可阻塞於裝置；一次一個；`setRate`、`flush`、`format` 不得等它們 |
| Flush | `flush`、`seek`；`FrameSource.reset` | 該元件的資料平面執行緒；`AudioOutput.flush` 在控制平面，立即返回；`reset` 在 Frame Graph 的 supervisor task，seek 時由根往下，段的 `next()` 未進行中 | 只丟棄內部狀態，不釋放資源                             |
| 釋放  | `deinit`                            | 控制平面；`DisplayPipeline` 在 Render 執行緒換新或解除綁定時釋放 | `FlowEngine` 保證在最後一次處理之後；`DisplayPipeline` 的 `deinit` 不得等 GPU；`DisplayConnection` 在其所有 pipeline 之後於控制平面釋放，可等 GPU；跨載入沿用時，每次其 pipeline 全部釋放後於控制平面呼叫 `releaseIdleResources`，同樣可等 GPU |

**輸出契約**：所有解碼器輸出 IOSurface-backed `CVPixelBuffer` 並填妥 `ColorInfo`，**不做色彩轉換**；YUV→RGB 由 Display Graph 掌控以保證品質一致。色彩以 `ColorInfo` 為準，`CVPixelBuffer` 的色彩 attachment 不屬契約、可能不完整（VT 為省每幀建立 `CGColorSpace` 的成本，只傳 BT.709 的轉移函數）；需要 attachment 的輸出依 `ColorInfo` 自行設定。輸出須依顯示順序且 PTS 遞增，重排序與 PTS 修正由解碼器模組負責（如 VT，見[解碼策略](#解碼策略)的顯示順序）。packet 沒有 `duration` 時由解碼器補上（如 VT 沿用前一幀的，與串流同 timescale、跟得上 VFR；首幀用 `VideoFormat.frameRate.frameDuration`）。`FlowFFmpeg`、`FlowDav1d` 共用 `PacketTimeline`（`FlowModuleAPI`）：依序號記下 packet 的 PTS、長度、世代與 `isDiscardable`，輸出時套用上述規則。

## 解碼策略

1. `FlowEngine` 依 `VideoFormat`（codec、profile、bit depth、色度格式、解析度）詢問所有已註冊 factory 的 `support()`：`.hardware` 優先於 `.software`，同級依偏好順序：先依 owner 在 `ComponentStore.owners` 的位置（模組依 App 組裝順序加在最後），同一 owner 依註冊先後；`.none` 附英文原因（如 `12-bit is not supported`）。
2. 建立或解碼發生致命錯誤時，`FlowEngine` 改用下一個 factory，並從播放位置以新世代與 `.exact` 重新解碼（從前一關鍵幀解到目標）；這不是使用者的 seek：不發出 `seek` Event、狀態不變；進行中的載入或 seek 改以同一目標與落點在新世代重新 seek、等它起播（見[逐幀](#逐幀)）。換用的解碼器輸出格式不同時，`DisplayBinding.setSource` 依新的 `StreamSpec` 重新編譯 Display Graph，舊格式留在佇列的幀不再繪製。解碼中換用時在背景建立，依當下註冊的 factory 並略過已失敗的；模組啟用、停用後的改選沿用同一換用，原本的解碼器不記為失敗（見[啟用與停用](modules.md#啟用與停用)）；換用、音訊格式變更與字幕切換都要停下執行緒、換元件再啟動，由 `PipelineCommandQueue` 一次一個依序執行。全部失敗時依序列出各次失敗（含載入時）與 `.none` 的原因（`PlayerError.detail` 與 log）並進入 `error`；載入時沒有解碼器的軌道不播放、原因記入 log，兩軌都沒有時以 `noPlayableTrack` 列出。音訊例外：有影片時只停用音訊，影片依 host time 單獨播放（同[播放規則](../codecs.md#播放規則)）；音訊輸出全部建立失敗時同樣處理。各種元件（含 demuxer、音訊輸出、presenter 與 runtime、字幕）都經 `ComponentSelector`：依序 `make`，記下失敗的 ID 與原因，首次建立與換用共用。
    - 音訊與影片同樣換 factory，不重試同一解碼器：解碼器只對無法繼續的錯誤拋錯（損壞的 packet 自行略過）。停用音訊後 Audio decode 執行緒仍消耗 packet，各世代的音訊立即結束，避免 Demux 卡在滿的 ring。
    - 例外：影片解碼器可繼續但失去參考幀時（如 VideoToolbox 在睡眠、換 GPU 後重建 session）拋 `VideoDecoderError.resetRequired`，由核心決定之後的處理與丟棄：沿用同一解碼器，不再送該世代的 packet，同樣從播放位置重新解碼（新世代先 `flush`）。在重設開始的世代出第一幀前再次要求重設，視為致命錯誤。
3. **格式協商**（[ADR 21](../architecture.md#架構決策)，同 FFmpeg `get_format`）：`FlowEngine` 把影像解碼器下游接受的排列（`PipelineRequest.acceptedPixelFormats`，由 `PlayerSession.acceptedPixelFormats(display:)` 取使用中 `DisplayRuntime` 的 `acceptedPixelFormats`，見[配對](rendering.md#runtime-介面)）交給 `support`、`make` 的 `accepting`，載入與換用皆然；縮圖則用 `ImageRuntime` 的（見[縮圖](#縮圖)）。解碼器從中選原生排列，能輸出的排列都不在集合內時回 `.none`（原因如 `no accepted layout for 10-bit 4:2:2`），在 `support` 就排除、不建立 session。`make` 後核心仍檢查 `outputFormat` 在集合內，違反者視同建立失敗、改選下一個。
4. 解碼器以 `outputIsNative` 回報 `outputFormat` 是否為原生排列，與來源格式一起列於[統計](player-api.md#統計)的 `video`。實作細節屬各模組，例如 `FlowVideoToolbox` 依色度格式與位元深度選輸出格式（4:2:0 → `nv12`／`p010`、4:2:2 → `nv16`／`p210`、4:4:4 → `nv24`／`p410`、單色 → `gray`／`gray10`，HEVC 的 RGB 同 4:4:4 → `nv24`／`p410`，G、B、R 在 Y'、Cb、Cr 的平面；`VideoRange`／`FullRange` 依來源 range），每種來源只有這一種排列，不在 `accepting` 內時回 `.none`（其他排列都要 VideoToolbox 轉換）。原生輸出以不帶 `kCVPixelBufferPixelFormatTypeKey` 建立的 session 實測（M4 Max，1080p 每幀指令數）：帶 `kCVPixelBufferMetalCompatibilityKey` 時一律為無損壓縮排列（如 `&8v0`、`&xv2`、`&L08`），公開的 Metal API 取樣只得到壓縮後的位元組；不帶時為同結構的非壓縮排列，要求它只多解壓（`VTDecoderXPCService` 多約 10～16%），視為原生，8-bit 的 `420v`、`422v`、`444v`、單色的 `L008`／`L010` 與 ProRes 的 16-bit `sv22`／`sv44` 即是（單色若要求 4:2:0，由 VideoToolbox 填入中性色度，多約 85%）。以下例外由 VideoToolbox 內部轉換：
    - 10-bit（單色除外）：非壓縮的原生為 packed 的 `p420`／`p422`／`p444`，每個 texel 含三個樣本，列內 bilinear 須在 kernel 內計算，GPU 時間的增加多於解碼端的節省，故要求 `x420`／`x422`／`x444`（1080p：比無損壓縮多約 18～25%，比 packed 多約 3～5%；`play-2160p60-hevc-hdr10`（4K HEVC 10-bit）改用 packed 時 `VTDecoderXPCService` 每幀指令少約 9%、footprint 少約 66 MB）。
    - 要求的位元深度與來源不同時同樣轉換（多約 70～80%），故輸出格式一律依來源位元深度。
    - ProRes 4444 有 alpha 時原生為 packed 的 `y416`，Display Graph 不支援 alpha，故一律要求 `sv44`（`p416`）、捨去 alpha；格式看不出有無 alpha，4444 一律回報非原生。ProRes 422 要求 `sv22`（`p216`），兩者皆保留來源的 10／12-bit。ProRes 沒有 configuration record，codec type 即容器的 fourcc（`apco`～`ap4x`）；只有畫面內編碼，`FrameReorder` 不需 POC，每幀自成 epoch、reorder depth 為 0。沒有 ProRes 引擎的晶片以不要求硬解的 session 解碼，`support` 回 `.software`。

**顯示順序**（`FlowVideoToolbox`）：VideoToolbox 即使開啟 temporal processing，HEVC 仍依解碼順序輸出（實測）；容器的 PTS 也可能缺失或錯誤（如有 B 幀卻 PTS 等於 DTS）。故 `FrameReorder` 不依 PTS 排序：

- `VTVideoDecoder.decode` 以 FFmpeg 的 H.264／HEVC parser 算出每個 packet 的 POC，遇 IDR（H.264）或 IRAP（HEVC）開新的 epoch，依 `(epoch, POC)` 排序。只把參數集、1 KB 以內的 H.264 SEI（picture timing 的 `pic_struct`，給[場序](#核心協定)）與第一個 slice 的前 1 KB 複製到預先配置的 buffer 交給 parser，不讀整個 packet。
- 較早 epoch 的幀都已送出，可直接推出；最新 epoch 等待的幀超過 reorder depth 時推出最前者（同 DPB 的 bumping）。reorder depth 為 demuxer 回報的 `VideoFormat.reorderDepth`（見[核心協定](#核心協定)），最多 16（DPB 上限），沒有時取 16。
- 推出前修正 PTS，比照 mpv 的 `crazy_video_pts_stuff`：每幀依序取解碼順序的下一個 DTS；PTS 缺失，或 PTS 不單調的次數多於 DTS 時改用 DTS；仍缺失或不遞增時用前一幀的 PTS 加其長度。顯示順序在後的幀已有較早的 PTS 也算不單調，故在推出 PTS 過大的幀之前就改用 DTS。`flush` 時重設。

**VP9**（`FlowVideoToolbox`）：

- 系統以 supplemental decoder 提供，`VTRegisterSupplementalVideoDecoderIfAvailable` 登記後 `VTIsHardwareDecodeSupported` 才回報；`VTVideoDecoderFactory` 首次求值時登記，啟用時的背景預熱即完成（M4 Max 約 10 ms）。沒有 VP9 硬解時 `support` 回 `.none`。
- 只取 profile 0／2 的 8／10-bit 4:2:0（profile 1／3 交給[軟解](#解碼策略)）；codec type 為 `kCMVideoCodecType_VP9`，`vpcC` 與 avcC／hvcC 同樣經 `SampleDescriptionExtensionAtoms` 傳入，仍要求硬體解碼器。原生排列同 HEVC：8-bit 為 `420v`，10-bit 為 packed 的 `p420`，故要求 `x420`。
- superframe（隱藏的 alt-ref 加顯示幀）整包送入不拆分，每個 packet 恰好產出一幀，依解碼順序輸出、沒有 POC：`FrameReorder` 每幀自成 epoch，reorder depth 為 0。

**AV1**（`FlowVideoToolbox`）：

- 只在有 AV1 硬解的晶片（M3 起）回報，`VTIsHardwareDecodeSupported` 不需先登記；codec type 為 `kCMVideoCodecType_AV1`，av1C 同 avcC／hvcC 經 `SampleDescriptionExtensionAtoms` 傳入，要求硬體解碼器。沒有 AV1 硬解時 `support` 回 `.none`，由 dav1d 軟解（見下）。
- 只取 Main（profile 0）的 4:2:0 與單色，8／10-bit；High（4:4:4）與 Professional（4:2:2、12-bit）建不了 session（M4 Max），回 `.none`、交給 dav1d。原生排列同 HEVC：8-bit 為 `420v`，單色為 `L008`／`L010`，10-bit 4:2:0 為 packed 的 `p420`（1080p），故要求 `x420`。1080p 10-bit 的 `VTDecoderXPCService` 每幀指令：無損壓縮 `&xv0` 約 3.7 M、`p420` 約 8.1 M、`x420` 約 8.7 M（M4 Max）。
- 每個 temporal unit 恰有一個顯示的幀（隱藏幀之後以 show_existing_frame 顯示），每個 packet 產出一幀、依解碼順序輸出：`FrameReorder` 每幀自成 epoch，reorder depth 為 0。
- Film grain 由 VideoToolbox 套用，與 dav1d 的輸出逐位元相同。1080p24 每幀指令（Flow 加 `VTDecoderXPCService`）約 2.7 M，dav1d 約 47 M（`play-1080p24-av1` 對照 `play-1080p24-av1-sw`）。

**軟解**（`FlowFFmpeg` 的 `FFmpegVideoDecoder`，`.software`，VideoToolbox 的 fallback）：

- `get_buffer2` 從 `CVPixelBufferPool` 取 IOSurface buffer 並 lock base address，frame 的平面直接指向 buffer 的平面；libavcodec 釋放 `AVBufferRef` 時 unlock 並釋放 `CVPixelBuffer`，回到 pool（列入 `scripts/zero-copy-allowlist`）。
- buffer 為軌道的畫面尺寸，右、下方以 extended pixels 留出 `avcodec_align_dimensions2` 要求的 coded size 與越界讀取，bytes per row 與平面 64-byte 對齊。畫面尺寸或 pixel format 與軌道不同時為致命錯誤，改用下一個解碼器。
- pool 以 `kCVPixelBufferPoolAllocationThresholdKey` 限制為參考幀數、frame thread 數與核心的 `heldFrames`（見[幀數預算](#幀數預算)）之和，超過視為錯誤而非再配置。
- **排列**：libavcodec 的軟解碼器只寫入低位對齊的平面 Y'CbCr，故選對應的三平面排列（如 `yuv420p`、`yuv422p10`），4:0:0 為 `gray`（H.264 填入中性色度，為三平面）；10／12-bit 的 4:0:0 為低位對齊的 `gray10le`、`gray12le`，12-bit 為 `yuv420p12` 等（H.264 只到 10-bit：手邊的編碼器做不出 12-bit 的樣本驗證，回 `.none`）；RGB（H.264 High 4:4:4 Predictive、HEVC RExt、VP9 profile 1／3）為平面 GBR，選 `gbrp`、`gbrp10`、`gbrp12`；不在 `accepting` 或沒有對應排列（如 14-bit）時回 `.none`，不在寫入時轉換。
- **同步**：`decode`、`drain` 返回前送出所有輸出，`framesInFlight` 為 0。播放開 6 個 frame thread（另開 slice thread）：第一個以外每個延遲一幀並佔一個 buffer；6 個在 M4 Max 解 4K 10-bit HEVC 約 200 fps，已超過 4K60，再多只增加延遲與記憶體；縮圖用 1 個。`outputDelay` 為 frame thread 數減 1 加重排序上限：H.264 為 `MAX_DELAYED_PIC_COUNT`（串流謊報時 libavcodec 會加大重排序 buffer）、HEVC 為 DPB 減目前的幀，皆取 16；MPEG-1／2／4 為一個 B 幀；VP8、VP9 依解碼順序輸出，為 0。
- **時間**：packet 的序號經 `AVPacket.opaque` 帶到 frame（`AV_CODEC_FLAG_COPY_OPAQUE`），frame 取回該 packet 的 PTS、長度與世代；缺少時用 libavcodec 的 `best_effort_timestamp`，仍不遞增時用前一幀的 PTS 加其長度。

**AV1 軟解**（`FlowDav1d` 的 `Dav1dVideoDecoder`，`.software`，VideoToolbox 的 fallback；libavcodec 不解 AV1）：

- 同軟解直接解碼到 `CVPixelBufferPool` 的 IOSurface buffer：`Dav1dPicAllocator`（`PicturePool`）取 buffer 並 lock base address，平面與 stride 交給 dav1d，dav1d 釋放 picture 時 unlock（列入 `scripts/zero-copy-allowlist`）。extended pixels 把寬高補到 128 的倍數再多 2 列，平面與每列 64-byte 對齊，滿足 dav1d 的 `picture.h`；建立 pool 時以一個 buffer 檢查平面的位置與 Cb、Cr 同 stride。畫面尺寸（superres、frame size override）、layout 或位元深度與軌道不同時為致命錯誤。
- packet 以 `dav1d_data_wrap` 直接包住、不複製，保留 `owner` 到 dav1d 放開（可能在 dav1d 的執行緒）；每個 packet 配置一次 `Dav1dRef`。PTS、長度、世代與 `isDiscardable` 依序號經 `Dav1dDataProps` 帶到 picture。
- **排列**：dav1d 寫入低位對齊的平面 Y'CbCr，同軟解選三平面排列，4:0:0 為 `gray`、`gray10le`、`gray12le`，RGB（identity matrix 的 4:4:4）為 `gbrp`、`gbrp10`、`gbrp12`。
- **呼叫**：每次 `dav1d_send_data` 之後只取一次 `dav1d_get_picture`（連續兩次會等最舊的 frame context 解完），直到 packet 送完；`drain` 取到沒有為止，`flush` 為 `dav1d_flush`。損壞的 OBU 略過該 packet，配置失敗為致命錯誤。
- **執行緒**：播放開 8 個，frame context 為 dav1d 依此預設的 3：M4 Max 解 4K60 10-bit 約 280 fps，16 個約 300 fps、CPU 時間相同。`outputDelay` 為 `dav1d_get_frame_delay`（3）。worker 由 dav1d 建立，QoS 為 default（實測不繼承建立者），低於 Video decode 執行緒。縮圖用 1 個、不套用 film grain。pool 上限為參考幀 8、frame delay、輸出與其 film grain 副本 2 與 `heldFrames` 之和。
- **Film grain**：dav1d 在 CPU 套用到另取的 buffer，參考幀不受影響；每幀指令比無 grain 多約 36%（`play-1080p24-av1-sw-grain` 對照 `play-1080p24-av1-sw`）。

**解碼器呼叫**：

- `kVTDecodeFrame_EnableAsynchronousDecompression` 不會讓 `VTDecompressionSessionDecodeFrame` 不阻塞，只在 Video decode 執行緒呼叫。
- 同一 session 的 VideoToolbox output callback 在同一執行緒依序執行（實測），只由 callback 存取的狀態（如 `FrameReorder` 的重排序緩衝）不需上鎖。
- libavcodec 可能阻塞等待 frame threading 的 worker，只在解碼執行緒呼叫；dav1d 同理，`flush` 等 worker 停下。

## Zero-copy

像素從解碼器輸出到顯示全程留在 IOSurface-backed `CVPixelBuffer`／`MTLTexture`；計數器、lint 與例外的登記見 [`benchmark.md`](../benchmark.md#zero-copy)。

- `CVPixelBufferPool` 與 VideoToolbox 輸出屬性一律設 `kCVPixelBufferIOSurfacePropertiesKey: [:]` 與 `kCVPixelBufferMetalCompatibilityKey: true`；軟解與 Frame Graph 段的 pool 經 `PixelBufferPool`（`FlowModuleAPI`）建立，並以 allocation threshold 限制同時存在的 buffer 數。
- 解碼器輸出原生排列；VideoToolbox 內部轉換的例外只列於[解碼策略](#解碼策略)。
- 送給 VideoToolbox 的 packet 以 `CMBlockBufferCreateWithMemoryBlock` 搭配 `CMBlockBufferCustomBlockSource` 直接包住 packet 記憶體，於 `FreeBlock` 歸還，不複製；送給 libavcodec 的，`FlowFFmpeg` 自己的 packet 直接借出其 `AVBufferRef`（不配置），其他以 `av_buffer_create` 包住並持有 `owner`，`padding` 不足 64 bytes 時由 libavcodec 複製。
- `CVPixelBuffer` 以 IOSurface 直接建立 `MTLTexture`（見 [`Metal4DisplayPipeline.render`](rendering.md#metal4displaypipelinerender)）。
- `CVPixelBufferLockBaseAddress` 只用於寫入在 CPU 產生的像素（如[字幕 overlay](subtitles.md#渲染)，每次改變寫一次；[軟解](#解碼策略)直接寫入 IOSurface）；GPU 處理的像素不在 CPU 讀取。
- 不以 `memcpy`、`Data(bytes:)`、`Array(buffer)` 複製像素，不在 CPU 轉換格式或色彩（`sws_scale`、vImage）。

## 時鐘與 A/V 同步

時鐘與同步策略屬 `FlowEngine`；`AudioOutput` 與 `Presenter` 只回報時間戳。

**時鐘**

- `PlaybackClock` 為錨點映射 `(hostTime, mediaTime, rate)`，以原子快照發布，其他執行緒無鎖讀取。
- **寫入者**：只有 `SyncController`。控制平面的寫入（載入與 seek 時停在目標、暫停、改速率）等進行中的即時寫入完成後一定生效。資料平面先讀時鐘的版本，再讀決策所依的狀態（世代、是否播放）；寫入時版本已變即放棄，下一次 callback 或 vsync 再試，所以過時的寫入不會推翻暫停或 seek。播放中改速率一律寫入（時鐘停住時寫回同一錨點），讀到舊速率的起播因此失敗、以新速率再試；暫停時改速率不寫停住的時鐘，以免首幀的停住失敗。
- **`ClockDriver`**：有音軌且該世代的音訊尚未播完時為 `audio`，由 Audio render 執行緒依聽到的時間起播與微調；否則為 `host`，依 host time 推進（音訊播完時 Audio render 執行緒把微調中的時鐘改回 `playback.rate`）：`play` 時影像已可起播即由控制平面啟動，否則由 Render 執行緒在發現時鐘停住的 vsync（vsync 停住時為備援 timer）啟動，不靠輪詢。世代第一次起播從起點（往前[逐幀](#逐幀)後的續播點，否則 exact seek 的目標或首幀），之後從暫停處繼續（往前逐幀把停住的時鐘移到該幀）。`display-resample` 鎖定該世代且時鐘在走時為 `display`：Render 執行緒推進時鐘，音訊只跟隨（見下方同步模式）；時鐘停住時照常由 `audio` 或 `host` 起播。
- 暫停中世代尚未起播時，首幀入列前（`FrameQueueWriter`）即把時鐘停在起點：Render 執行緒取得該幀、或輪詢看到首幀已入列（未繪製也可能判定起播，見[狀態機與 Seek](#狀態機與-seek)）時，時鐘已在那裡，keyframe seek 的位置因此跟著畫面，不必等繪製。
- 音訊時間＝`AudioOutput` 回報的 (sample time, host time) 扣除輸出延遲（裝置、串流、safety offset、緩衝、time-stretch）；裝置變更時重新查詢延遲。
- 音訊起播時把時鐘錨定在首個樣本被聽到的未來時間，之前時鐘最多早一個輸出延遲（藍牙約 200 ms）；回報的位置（`SyncController.position`）因此不早於世代的起點。時鐘本身不夾住（微調依它重新錨定），這段期間暫停時鐘仍停在稍早處。
- 音訊時間與時鐘的誤差小於 50 ms（`hardResyncThreshold`）時以 ≤ 0.5% 的速率微調收斂；超過時直接重新錨定，可向前或向後跳。播放中只差 50 ms 內的倒退不重新錨定，維持連續以免重複幀。
- 音訊不連續（換裝置）或 underrun 後重新錨定。
- `AudioOutput` 停止並重啟後，回報的 host time 須與已消耗的樣本一致；核心另保證「聽到的時間」不早於現在，防止輸出的 host time 停住時時鐘倒退。
- 核心經 `HostClock` 協定取得時間與等待：期限一律為 `HostTime`（monitor 的輪詢、Render 執行緒備援 timer），只在設定 `CFRunLoopTimer` 時換算。測試注入虛擬時鐘（`ManualHostClock`），等待只隨測試推進時間。

**同步模式**（Property `video.sync`）

- **`display-resample`（預設）**：顯示器主導：每幀固定顯示整數或半整數次刷新（如 24p 在 120Hz 每幀 5 次、119.88 fps 在 120Hz 每幀 1 次、23.976p 在 60Hz 以 3:2 交替），影片速度調整 ≤ 1%，音訊以同樣比例重取樣並修正輸出裝置的漂移（見[重取樣](audio.md#重取樣)）。條件為最高刷新率在 1% 內為實際播放幀率的整數倍或半整數倍（`FramePacing` 求出 `DisplayCadence`），且音訊不是直通。
- **`audio`**：音訊時鐘主導（無音訊時為 host time），視訊依時鐘丟／重複幀，音訊不調整；`display-resample` 的條件不符時也是如此。
- **刷新格線**：`DisplaySync`（Render 執行緒）依 vsync 的呈現時間計數最高刷新率的格，週期從 1/R 起以加權最小平方法修正，所以 callback 的速率（24 或 120Hz）與略過的 callback 不影響時鐘。鎖定時第 j 格顯示媒體時間 `media₀ + (j − j₀) × V`（V 為每次刷新的媒體時間）。時鐘從不跳動：以量測的刷新率推進，微調至多 1e-4（偏差超過 2 ms 時至多 5e-4，降到 1 ms 內再回到 1e-4；速率每 100 ms 至多變 1e-4），讓 A/V 偏差收斂到約 0（24Hz callback 鎖定時最多差約 ±20.8 ms，約 40 秒收斂）。格線相對時鐘移動超過 1/4 格（如 display link 以另一個相位重啟）時，從時鐘重建格線，不移動時鐘。
- **遲滯**：格線收斂且規律、量測的速度在 1% 內、音訊不是直通，且音訊驅動時它與時鐘的誤差小於 2 ms，持續 1 秒才鎖定；速度超過 1.2%、格線不規律或 cadence 改變（換螢幕、Frame Graph 的輸出幀率、`playback.rate`、`video.sync`）即離開。暫停、seek、改速率由控制平面寫入時鐘，鎖定在下一個 vsync 讓出，之後條件仍成立即重新鎖定、不再等待；暫停時 vsync 停住，恢復後沿用原本的格線。
- **音訊跟隨**：鎖定時 Audio render 執行緒不寫入時鐘，以時鐘速度 ÷ `playback.rate` 重取樣，並以 4 秒的時間常數、至多 0.1% 修正聽到的音訊與時鐘的誤差。音訊不連續、underrun 或誤差超過 20 ms 時為 fault：音訊先記下 fault 再照常寫入時鐘，Render 執行緒離開，10 秒後才再鎖定（每次 fault 加倍，至多 160 秒）；漂移修正停在上限 10 秒時同樣離開。
- **統計**：實際的模式、每幀的刷新數與速度修正列於 `PlayerStatistics.sync`，顯示於統計 OSD 與 MCP `statistics`（見[統計](player-api.md#統計)）。
- **寫入**：Render 執行緒每次寫入都以自己上次寫入的版本為準，其他寫入者（控制平面、fault 的音訊）寫過即離開，不會蓋回去；只是寫入旗標被占用時保持鎖定，下一個 vsync 再寫。

**刷新率**：節奏屬核心。`FramePacing` 依實際播放的幀率（顯示來源的幀率 × `playback.rate`；顯示來源的幀率為 `StreamSpec.pacingRate`，即 `VideoFormat.frameRate`，有 Frame Graph 時為最後一段輸出的，soft telecine 為場的格線 `timeGrid`（見[核心協定](#核心協定)）；`FrameRate` 為有理數，如 24000/1001）與顯示目標的 `refreshRateRange` 算出 `FrameRateRange`（最小、最大、偏好）：最高刷新率在 1% 內為該幀率的整數倍時偏好該幀率，每幀得到相同次數的 refresh、Render 執行緒每幀只醒一次（ProMotion／VRR，如 24p → 120Hz 的 5:5 pacing、30p 在 60Hz、24p 以 1.25 倍速在 120Hz 偏好 30Hz）；`display-resample` 時改偏好最高刷新率 ÷ 每幀的刷新數（如 23.976p 在 120Hz 偏好 24Hz，callback 恰在格上）；其他情況（含半整數倍）為整個範圍、偏好最高刷新率。載入與 seek 到 `playbackRestart` 前改交出整個範圍、偏好最高刷新率（`FramePacing.Plan.restartRange`），首幀少等 vsync、上屏也較快（M4 Max 的 120Hz 螢幕上，`CAMetalDisplayLink` 從繪製到上屏 60Hz 約 50 ms、120Hz 約 42 ms；PERF-02），起播後再交出上述範圍。核心以 `Presenter.setFrameRateRange` 交出，presenter 原樣套用（如 `CAMetalDisplayLink.preferredFrameRateRange`）；`refreshRateRange`（如換螢幕）、`playback.rate` 或 `video.sync` 變化時重新計算，結果不同才再交出，不重建 pipeline。

**選幀**（Render 執行緒，每 vsync；`RenderLoop` 的元件見[執行緒與元件](rendering.md#執行緒與元件)）

1. `DisplayTimebase` 每個 vsync 只讀一次時鐘（`display-resample` 鎖定時改由 `DisplaySync` 依刷新格線給出時間）：以 display link 的 `targetPresentationTimestamp` 加上量測到的呈現延遲（`PresentationLatencyEstimator`：實際上屏時間 − `targetPresentationTimestamp` 的指數平均），換算該次繪製實際顯示時的媒體時間；同一次讀取也決定時鐘是否在走。
2. `FrameScheduler` 以 `FrameSelector` 選 `pts ≤ t` 的最新幀，被略過的幀計為丟幀；邊界加遲滯（refresh interval 的 1/4）避免 cadence 抖動。新世代的首幀即使時鐘已越過（Render 執行緒落後）也先顯示一個 vsync，下一個 vsync 再追上。`display-resample` 鎖定時改依格線的媒體時間加上鎖定時選定的偏移選幀、不加遲滯：偏移讓幀的邊界落在兩格中間，每幀即得到固定次數的刷新（如 3:2 交替）；誤差以 `pts` 計，VFR 與毫秒時間戳也不失步。時鐘停住且有往前逐幀等待時，`FrameStepper` 改取佇列的下一幀（見[逐幀](#逐幀)）。
3. 幀、plan 或 overlay 有變時交由 `DisplayPipeline` 繪製；`Presenter` 回報實際顯示時間，用來校正呈現延遲並統計延遲幀：比呈現延遲再晚超過半個 refresh 才算；固定的延遲（如 GPU 負載重的 plan 每幀都晚一個 refresh）已由第 1 步補償，不算。
4. `VideoProgress` 發布選到的幀（`shownFrame`，[逐幀](#逐幀)的起點）、已顯示、已排空與落後程度：佇列已空時，目前的幀顯示超過名目幀長的時間，以原子變數交給 Video decode 執行緒（`PlaybackAtomics.videoLag(in:)`）。
5. vsync 停住（如視窗被遮住）時，Render 執行緒以備援 timer 依時鐘消耗到期的幀，避免解碼卡在高水位；這些幀未繪製，計為隱藏幀而非丟幀。

**起播、Seek、暫停、倍速**

- 起播與 seek：新 `generation` 的首個音訊樣本與視訊幀都就緒才啟動時鐘；音訊裁掉目標時間前的樣本，視訊先顯示首幀。
- 往前逐幀後恢復播放：音訊重新裁掉續播點前的樣本，聽到的時間把時鐘錨定在續播點（見[逐幀](#逐幀)）。
- 暫停時 Frame Graph 補滿 `FrameQueue` 即停止。
- 暫停時 `rate = 0` 並停止 display link，只在畫面需更新（seek、往前逐幀、顯示目標或參數變更）時繪製單幀。`playback.rate` 改變時重新錨定，音訊以保持音高的 time-stretch 播放；`AudioOutput.setRate` 不中斷輸出（見[倍速](audio.md#倍速)）。
- EOF：音訊先結束改由 `host` 推進（`display-resample` 鎖定時繼續由顯示器推進，視訊排空時離開並把時鐘改回 `playback.rate`）；視訊結束時停在最後一幀。

## 狀態機與 Seek

```
idle → loading → ready → playing ⇄ paused
                 └───────────────→ paused
playing → ended
{ready, playing, paused, ended, seeking} → seeking → {ready, playing, paused}
任何狀態 → loading（load）、idle（stop）；idle 以外 → error（fail）
```

- `PlaybackStateMachine` 判定轉移，seek 中另記完成後的狀態（`seeking(resume:)`，seek 中的 `play`、`pause` 只改它）與是否播放中；`PlayerSession` 先檢查狀態再轉移，不合法的轉移視為 bug（`assertionFailure`）。狀態（`PlaybackState`，定義於 `FlowPlayerAPI`）每次轉移後以 `playback.state` 公開；失敗原因轉為 `PlayerError`（見[錯誤](player-api.md#錯誤)）。`shutdown()` 後取消註冊 Command，不再建立 pipeline 與執行緒。
- Load：已開啟媒體時先在背景開啟來源與 demuxer（`MediaPipelineBuilder.open`），成功後才卸載舊媒體並轉為 `loading`，開不了則維持原狀態（見 [`load`](player-api.md#commandproperty-系統)）；未開啟媒體時由 `MediaPipelineBuilder.build` 一次完成開啟與建立，中途不回到 main actor（PERF-02）。
- Seek（`MediaPipeline.seek`）把新的 generation、目標與落點（`SeekLanding`，見[逐幀](#逐幀)）以 `SeekEpoch` 一次原子發布（各執行緒不會讀到別次 seek 的目標），再經 `SyncController.hold` 停在目標、經 `DemuxStage.requestSeek` 請 Demux 執行緒呼叫 `Demuxer.seek`、喚醒解碼執行緒並呼叫 `AudioOutput.flush`，不需要同步等待；各 ring 由消費端丟棄舊世代的幀與樣本（控制平面不清空 SPSC ring，以維持單一生產者、單一消費者），解碼器的 `flush` 在其資料平面執行緒呼叫。
- Seek 與載入的完成條件（`RestartTracker`）：新世代的首幀已渲染、最後一幀已顯示（`videoDrained`，如 seek 到結尾），或首幀已入列且尚無 display pipeline 或已等滿 `displayWaitLimit`（display link 被節流時）；需要播放時另等音訊開始。
- 完成後的狀態依 `playback.paused`：未暫停為 `playing`；暫停時為 `paused`，seek 前為 `ready` 則仍為 `ready`。從 `ended` seek 也依此規則。
- `SeekMode`：`.keyframe`（拖動時即時預覽）與 `.exact`（放開後精準定位，從前一關鍵幀解碼至目標）。
- 相對 seek 以進行中 seek 的目標為基準（到 `playbackRestart` 為止），否則以目前位置；連按方向鍵因此累加（同 mpv）。目標一律 clamp 到 0 與長度之間。
- **無法 seek**：`Demuxer.isSeekable` 為 `false`（直播，或以位元組讀取、來源不可 seek，如不支援 range 的伺服器）時 `playback.seekable` 為 `false`：`seek` 與往回逐幀拋 `notSeekable`、播放繼續，往前逐幀只取佇列中的幀；`load` 的起點與播完後 `play` 的從頭播放不作用。核心也不呼叫 `Demuxer.seek`：重新解碼（換用、重設解碼器，音訊格式變更等）的新世代從 Demux 執行緒接著讀的 packet 開始，各軌從下一個關鍵幀起（`PacketRouter`），時鐘從其第一幀起，不回到原位置；切換字幕軌不重讀（見[軌道選擇](subtitles.md#軌道選擇)）。
- `Demuxer` 拋錯（`readPacket`、`seek`）不當作 EOF：Demux 執行緒停止，控制平面以 `demuxFailed` 進入 `error` 並發出 `endFile(.error)`；解碼器錯誤見[解碼策略](#解碼策略)。

### 逐幀

`frame-step`（同 mpv；幀數 1 或 −1，負數往回）先暫停，再顯示畫面上那一幀的下一幀或上一幀。往前由 Render 執行緒取 `FrameQueue` 中已解碼的下一幀，不 seek；往回 seek 到上一幀（同 mpv）。

**往前**（同 mpv `frame-step` 的 `mute` 模式，但不起播音訊）：

- **要求**：控制平面把當前世代要求的步數加一並啟動 vsync。`PlaybackAtomics.frameSteps` 的要求數（控制平面寫）與完成數（Render 執行緒寫）各與世代合為一個原子值，以 `Generation` 的方式比較、跨越回繞仍正確。
- **上限**：等待中的步數最多 2（進行中的一步與下一步）：按住按鍵依按鍵重複的速率前進、不累積，解碼跟不上時放開按鍵也不會多走。
- **取幀**：Render 執行緒只在時鐘停住時讀取要求數，播放中不讀；vsync 與 `catchUp` 共用 `FrameStepper`。有等待中的步驟且佇列的下一幀屬當前世代時，先讀時鐘的版本，再以 `SyncController.stepped` 的 wait-free 寫入把時鐘停在該幀的 PTS、記為該世代的續播點；寫入成功才取出該幀（`FrameSelector.step`）、發布 `shownFrame`、依該 PTS 選取 overlay（越過 `refillAt` 時喚醒 Subtitle 執行緒）並繪製，完成數加一。寫入失敗表示控制平面剛 seek 或 play：不取幀，seek 使步驟作廢，play 已取消它，其餘下一個 vsync 再試。
- **等待**：佇列沒有下一幀時步驟保持等待、vsync 不停，直到解碼器補上（暫停中解碼仍補到高水位；佇列的 push 不喚醒 Render 執行緒）；當前世代已全部入列時以最後一幀完成、不動。完成後 vsync 依[閒置](rendering.md#閒置與停頓)規則停止（PERF-04）。
- **續播點**：時鐘、音訊與字幕從同一處繼續：該世代的起點（`PlaybackAtomics.startTime(of:)`）以續播點優先，host 驅動尚未起播的世代從它起播，起播過的本就從停住處繼續；Audio render 執行緒每次 callback 多讀一個原子值，續播點改變時重新修剪到它，聽到的時間把時鐘錨定在該處（見[起播、Seek、暫停、倍速](#時鐘與-av-同步)）。否則音訊從暫停處接續，音訊驅動把時鐘拉回，畫面停住數幀並播出跳過的音訊。
- **事件**：狀態不變（`ready`、`paused`），不經 `seeking`，不發出 `seek` 與 `playbackRestart`（同 mpv）；`PlaybackMonitor` 在要求前就開始輪詢（Render 執行緒可能在第一次輪詢前完成步驟），到步驟完成後發布 `playback.position`（停住的時鐘）。
- **取消**：`play` 把要求數設為完成數，從畫面上的幀播放；seek、重新解碼與載入開始新的世代，等待中的步驟隨之作廢。
- **讀不到下一幀**：暫停時音訊不取樣本，音訊 packet 填滿 ring 後 Demux 執行緒停止讀取（預設每軌 1024 個 packet，AAC 約 20 秒）。步驟等待時佇列（有 Frame Graph 時含根佇列）與影像 packet 皆空而音訊 packet 的 ring 已滿，即改以 seek 前進：判定看不到解碼中的 packet，其幀可能在判定後被 Render 執行緒取走，故控制平面先取消等待中的步驟，待 Render 執行緒做完進行中的 vsync 或 `catchUp`，仍有步驟未完成才從畫面上的幀 seek。消耗 packet 的執行緒不接收 packet 時（如暫停的 Audio decode）仍丟棄舊世代的 packet，seek 後 Demux 執行緒才能讀新世代的 packet。

**以 seek 實作**（往回，與上述讀不到下一幀時往前）：seek 到畫面上那一幀的上一幀或下一幀，與 seek 相同經過 `seeking`、發出 `seek`（目標為畫面上那一幀的 PTS）與 `playbackRestart`，音訊、字幕與位置一併跟上。

- **畫面上的幀**：Render 執行緒每次選到新的幀（vsync、`catchUp` 與往前逐幀）即把世代與 PTS 一次原子寫入 `PlaybackAtomics.shownFrame`，不上鎖、不配置。控制平面取當前世代的那一幀；Render 執行緒尚未選（如 display link 被節流）時取當前世代最先入列的幀，暫停中它就是下一個顯示的幀；當前世代沒有幀時，舊世代的幀仍在畫面上，取它。以 PTS 而非幀率定位，VFR 也逐幀。
- **落點**：`SeekEpoch` 以 `SeekLanding` 記錄先顯示哪一幀、時鐘從哪裡起播，由 `FrameQueueWriter` 之前的 `SeekLandingFilter` 依 PTS 過濾；逐幀的時鐘停在顯示的幀的 PTS，而非目標。
    - **下一幀**（`frameAfter`）：暫存 PTS 不大於目標的最後一幀，第一個大於目標的幀到達即丟棄它；畫面上已是最後一幀時沒有這樣的幀，解碼結束後顯示暫存的幀（同 mpv 越過結尾的 hr-seek）。
    - **上一幀**（`frameBefore`）：暫存 PTS 小於目標的最後一幀，第一個不小於目標的幀到達時先送出它；畫面上是第一幀時沒有暫存的幀，再顯示畫面上的幀。`Demuxer.seek` 的目標為該 PTS 減 1 ns，畫面上是關鍵幀時才會從前一個關鍵幀解碼。
    - Demuxer 都以 `.exact` seek，從之前的關鍵幀解碼。
- **重新解碼**：解碼器換用、重設或格式變更發生在 `playbackRestart` 前時，時鐘可能還停在目標而非落點的幀，從位置 exact seek 會回到原來那一幀，故以同一目標與落點重新 seek（`MediaPipeline.restartDecoding`）。往前逐幀停住的時鐘就是位置，從它 exact seek 即可。

**只暫停**：seek 進行中（含上一次往回逐幀），按住按鍵因此依解碼速度逐幀；往前時已 `ended`，或畫面上已是最後一幀（當前世代已全部入列且 `FrameQueue` 已空）；沒有影像（同 mpv，純音訊不逐幀；沒有 presenter 時不解碼影像，同樣如此）。

## Presenter

`Presenter` 協定定義於核心，回報顯示目標（`DisplayTarget`：尺寸、Retina 倍率（每點的像素數）、可切換的刷新率範圍、螢幕可達的 EDR headroom、輸出能力 `OutputCapability`）、每個 vsync 的時間與當前 EDR headroom（`VSyncTiming`），與每幀實際顯示時間；畫進它的 GPU 資源屬與它配對的 `DisplayRuntime`（見 [Runtime 介面](rendering.md#runtime-介面)）。`DisplayTarget` 只描述螢幕；drawable 尺寸、格式與色彩由 `DisplayPlan.Output` 決定，核心在新 plan 的 pipeline 建好後以 `Presenter.apply` 交給 presenter 套用（見[輸出色彩](rendering.md#輸出色彩)）。顯示目標變化時通知 `FlowEngine`：重新編譯 Display Graph，`DisplayPlan` 相同即沿用；刷新率不在 plan 中，只重新計算 `FrameRateRange`（見[時鐘與 A/V 同步](#時鐘與-av-同步)）。實作在 `FlowMetal`：

- **`MetalLayerPresenter`**：預設。`CAMetalLayer` 由 Render 執行緒上的 `CAMetalDisplayLink` 驅動（第一幀之前為 timer，見[執行緒與元件](rendering.md#執行緒與元件)）；`DisplayTarget.headroom` 取自所在螢幕的 `maximumPotentialExtendedDynamicRangeColorComponentValue`，當前 headroom（隨亮度變動）取自 `maximumExtendedDynamicRangeColorComponentValue`，於螢幕參數變更時更新，隨每個 vsync 交給核心，不重新編譯。輸出能力為 `OutputCapability.compositor`。依 plan 套用 drawable 尺寸（見[視窗大小影響縮放的路線](rendering.md#視窗大小影響縮放的路線)）、layer 的色彩空間、drawable 格式、HDR metadata、tone mapping 與 EDR（見[輸出色彩](rendering.md#輸出色彩)）。
- **`OffscreenPresenter`**：以虛擬 vsync 渲染到 IOSurface，不需視窗；以 `@_spi(Benchmark)` 開放，僅供 Benchmarks 自行註冊（見 [`benchmark.md`](../benchmark.md#基礎設施)）。沒有虛擬 vsync 時（`init(size:pixelFormat:)`）由呼叫端直接 render，供測試與 Micro。

## 縮圖

進度列懸停時的預覽（PLAY-06），經 `PlayerAPI.thumbnail(at:maxSize:)` 取得。由核心另開一條與主播放互不共用的縮圖 pipeline，主播放的熱路徑沒有新增工作。

- **結果**：`time` 之前（含）的關鍵幀，縮到 `maxSize` 像素內、保持顯示比例（含 `video.rotate`）。`VideoThumbnail` 為關鍵幀 PTS、尺寸與不透明的 `contents`（標好色彩空間的 IOSurface，供 `CALayer.contents`，不經複製；`FlowPlayerAPI` 不匯入 IOSurface，同 `PresentationSurface`）。沒有影像、`window.thumbnails` 關閉或失敗時為 `nil`；被較新的請求取代或呼叫端取消時拋 `CancellationError`。
- **隔離**：`ThumbnailService`（main actor）在第一次請求時，於 `Flow.Thumbnail`（序列 `DispatchQueue`，utility QoS，低於資料平面）另開 `MediaSource`、`Demuxer`（只啟用影像軌）、影片解碼器與影像 renderer，不與主播放共用元件、佇列、執行緒或 GPU 佇列。
    - 先選 `ImageRuntime`，解碼器再依它的 `acceptedPixelFormats` 協商（見[解碼策略](#解碼策略)），以 `VideoDecoderFactory.makeBackground` 建立：預設同 `make`；VideoToolbox 不標 realtime，讓主播放的 session 優先。
    - `ImageRuntime.makeImageRenderer()` 建立 `ImageRenderer`，`render(_:plan:)` 依 `DisplayPlan` 畫進新的 IOSurface 並等 GPU 完成；`Metal4DisplayRuntime` 的 renderer 有自己的 command queue、residency set 與 uniforms，共用 pipeline state，與播放同樣經 `DisplayEncoder` 編碼，不計入 `FlowMetrics`（只量播放路徑）。
- **只解關鍵幀**：`seek(.keyframe)` 後讀到影像軌第一個關鍵幀，`decode`、`drain` 取出一幀後 `flush`；之後的幀不讀不解。
- **色彩**：以 `OutputCapability.sdr` 編譯 Display Graph：8-bit SDR，HDR 由 Graph tone mapping（見[內建步驟](rendering.md#內建步驟)、[輸出色彩](rendering.md#輸出色彩)）；不套用色彩調整。
- **節流與取消**：一次只處理一個請求；等待中只留最新一個，被取代者拋 `CancellationError`；呼叫端取消即移除尚未開始的請求。進行中的請求做完並寫入快取。`FlowUI` 以整數點量化懸停位置，同一點不重複請求。
- **快取**：以關鍵幀 PTS 為 key，讀到關鍵幀 packet 後已有即不解碼；另記請求時間對應的關鍵幀，同一位置不再讀檔。上限 `EngineConfiguration.thumbnailCacheBytes`（預設 16 MiB），超過時淘汰最久未用的；尺寸或 `video.rotate` 改變時清空。
- **生命週期**：`load` 完成後才接受請求；卸載時丟棄等待中的請求、清空快取，取消進行中的讀取（見[中斷](#中斷)），並在 `Flow.Thumbnail` 釋放元件。閒置 `thumbnailIdleTimeout`（預設 10 秒）後釋放解碼器、demuxer 與 renderer，快取保留到換檔，下次請求再開啟；`window.thumbnails` 設為 `false` 時立即釋放。未請求過時不建立任何元件、執行緒或 GPU 資源。
- **記憶體**：快取上限，加上使用中的一個解碼器（只解關鍵幀，surface pool 小）與一張輸出。
- **可觀測性**：每個請求一個 `Thumbnail` signpost interval（讀關鍵幀、解碼、繪製）。
