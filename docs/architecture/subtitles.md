# 字幕

> 字幕軌的解碼、選擇、預先繪製與交給 Display Graph 的方式。總覽見 [`architecture.md`](../architecture.md)。

核心定義 `SubtitleDecoder`（packet → `SubtitleEvent`）與 `SubtitleRenderer`（`SubtitleEvent` → `OverlayFrame`），並負責字幕軌選擇、執行緒與時間對齊；解碼與繪製由模組實作。`FlowFFmpeg` 解碼文字字幕（見 [FFmpeg](modules.md#ffmpeg)，格式見 [`codecs.md`](../codecs.md#字幕)），`FlowLibass` 繪製（見[渲染](#渲染)），`Metal4DisplayRuntime` 合成 overlay（見[內建步驟](rendering.md#內建步驟)）。

## 契約

定義於 `FlowModuleAPI`，皆採 factory + 實例協定：

```swift
// FlowMedia：Track.Format.subtitle(SubtitleFormat)；資料與附件串流為 .other
public struct SubtitleFormat: Sendable, Equatable {
    public var codec: CodecID          // .movText、.subrip、.webvtt、.ass、.pgs、.dvdSubtitle
    public var codecTag: UInt32?       // 容器的 fourcc；沒有時為 nil
    public var extradata: [UInt8]      // tx3g sample description、ASS header、VobSub palette
    public var size: PixelSize?        // 點陣字幕的畫面、timed text 的文字框
}

public enum SubtitleEvent: Sendable {
    case ass(ASSEvent)                 // 文字字幕一律轉為 ASS
    case bitmap(BitmapEvent)           // 畫面尺寸與 premultiplied BGRA 的矩形；空 = 清除
}

public struct ASSEvent: Sendable {
    public var pts: MediaTime
    public var duration: MediaTime?    // nil = 直到下一個事件
    /// Matroska 格式事件行（ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text）：
    /// 即 libavcodec 的輸出與 `ass_process_chunk` 的輸入，兩端免轉換
    public var line: String
}

public protocol SubtitleDecoder: AnyObject {           // ModuleContext.components
    var kind: SubtitleKind { get }     // .ass / .bitmap；make 後固定，決定 renderer
    var assHeader: String? { get }     // 文字字幕軌的 styles；點陣字幕為 nil
    // 附加到 events：核心清空後重用，每個 packet 不配置陣列
    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws
    func flush()
}

public protocol SubtitleRendererFactory: Sendable {    // ModuleContext.components
    var id: String { get }
    func support(for kind: SubtitleKind) -> Bool
    func make(assHeader: String?, attachments: [Attachment]) throws -> any SubtitleRenderer
}

public protocol SubtitleRenderer: AnyObject {
    func add(_ event: SubtitleEvent)
    func flush()
    /// nil = 沒有可見字幕；內容未變時回傳同一個 OverlayFrame（同一個 image）；target 或 style 改變時重繪
    func render(at time: MediaTime, target: OverlayTarget, style: SubtitleStyle) -> OverlayFrame?
}

public struct SubtitleStyle: Sendable, Equatable {
    public var scale: Double           // sub.scale
    public var position: Int           // sub.pos
}

public struct OverlayTarget: Sendable, Equatable {
    public var size: PixelSize         // drawable 像素
    public var video: PixelRect        // 影片在 drawable 中的位置
}

public struct OverlayFrame: @unchecked Sendable {
    public let image: CVPixelBuffer    // IOSurface-backed BGRA，premultiplied，sRGB
    public let rect: PixelRect         // image 在 target.size 中的位置
    public let target: OverlayTarget   // 繪製時的目標；輸出尺寸不同時等比縮放並置中
}
```

- `SubtitleDecoder`、`SubtitleRenderer` 的方法在 `make` 之後只在 Subtitle 執行緒呼叫；`make` 在控制平面，可阻塞。
- `SubtitleRendererFactory.make` 收到 `Demuxer.attachments`（內嵌字型）。
- **選擇**：解碼器依 `support` 排序（`.hardware` 優先於 `.software`，同級依[偏好順序](engine.md#解碼策略)），依序 `make`，解碼器建立後再取第一個 `support(for: decoder.kind)` 且 `make` 成功的 renderer，都成功才採用，否則換下一個解碼器；失敗原因記入 log。沒有可用的解碼器或 renderer 時不啟用字幕，影音照常播放；與 presenter 配對的 display runtime 沒有 `overlay` 步驟時同沒有 renderer：改配到它時字幕關閉，改配回有它的 runtime 後再次選擇字幕軌才恢復（見 [Runtime 介面](rendering.md#runtime-介面)）。
- **失敗**：`decode` 拋錯時 Subtitle 執行緒停止解碼並以 `Task { @MainActor }` 回報，控制平面把 `sub.track` 寫為 `nil` 並關閉該軌，不換 factory。

## 軌道選擇

- Property `sub.track`（同 mpv `sid`）：檔案中字幕軌的序號，從 1 起依容器順序，`nil` 為關閉；值為實際啟用的軌（見 [`properties.md`](../properties.md#字幕)）。
- **載入**：依系統的偏好語言（`Locale.preferredLanguages`，經 `EngineConfiguration.subtitleLanguages`）依序比對各軌語言（ISO 639-2 的 B、T 與 BCP 47 視為同一語言），取第一個有字幕軌的語言；同語言多條時，標明相同文字者（如 `zh-Hant`、`zh-TW`）優先於未標明者（如 `chi`），其中地區也相同者（如 `pt-BR`）再優先，之後依預設旗標與容器順序，標明不同文字者不符合。都不符合時啟用第一條有預設旗標的字幕軌，否則關閉；在 `fileLoaded` 之前寫入 `sub.track`。
    - **標題**：libavformat 只讀 Matroska 的 ISO 639-2 語言、不讀 BCP 47，故語言未標明文字與地區的軌改由標題補上：該語言在 CLDR 有 locale 的文字與地區，以英文或該語言的名稱出現在標題（如「繁體中文」、`Português (Brasil)`；有大小寫的文字須為完整的詞，包含在語言名稱內者不算，如 `Serbian`、「日本語」）、標題中的語言標籤（如 `zh-TW`、`fr-CA`），以及 CLDR 沒有的中文慣用寫法（如 `CHT`、`CHS`、「繁」）。指出兩種文字者（如「简繁双语」）視為未標明。
- **清單**：唯讀 Property `playback.tracks` 列出各軌的序號、編碼、語言、標題、預設旗標與是否選用，供 UI 選單與 MCP（見 [`properties.md`](../properties.md#播放)）。
- **UI**：`Subtitles` 選單寫入 `sub.track`（見[平台整合](player-api.md#平台整合)）；J／⇧J 為 `cycle sub.track`（`up`／`down`），在各軌與關閉間循環。
- **切換**：播放中改 `sub.track` 時，先請 Demux 執行緒停用原軌（否則它寫滿無人讀取的 ring 後停住，影音斷糧），再停止原本的 Subtitle 執行緒，以當下註冊的 factory 在背景建立新的解碼器與 renderer；完成後寫入實際啟用的軌與 `playback.tracks`，再發出 Event `trackSwitched`。連續變更與解碼器換用、音訊格式變更依序處理（`PipelineCommandQueue`），尚未開始就被後來的變更取代者略過；輪到時才與正在播放的軌比較，切換中改回原軌也生效。
- **重讀**：新軌的 packet 已被 Demux 執行緒略過。`DemuxWorker` 收到字幕槽的新佇列後以 `setEnabledTracks` 啟用該軌，並以 `.keyframe` 重新定位到 min(播放位置, 各影音軌已讀到的時間)；之後 `PacketRouter` 丟棄影音軌時間不超過已讀者的 packet，字幕軌的 packet 送進新佇列。不遞增 generation，影音不中斷（同 mpv 的 refresh seek）；已送出結束標記的軌不再送出。無法 seek 的媒體不重讀，新軌從之後讀到的 packet 起。
- **零成本**：沒有字幕軌、`sub.track` 為 `nil`、沒有影像或沒有 presenter 時，不建立 Subtitle 執行緒、字幕的 packet 佇列與 overlay 佇列，demuxer 不啟用字幕軌，Render 執行緒的 overlay 選取只有一次 `nil` 判斷。

## 調整

Property `sub.delay`、`sub.scale`、`sub.pos`（同 mpv `sub-delay`、`sub-scale`、`sub-pos`，見 [`properties.md`](../properties.md#字幕)）在載入時隨 `PipelineRequest` 交給第一個 `SubtitleWorker`，之後經 `SubtitlePlayback.setAdjustment` 與 `OverlayTarget` 合為同一個 `LatestMailbox` 的值；任一改變即遞增 serial（見 [Subtitle 執行緒](#subtitle-執行緒)），暫停中也立即重繪。

- **延遲**：Subtitle 執行緒以字幕時間（媒體時間 − `sub.delay`）記錄事件區間、探測與呼叫 `render`，寫入 overlay 佇列的開始時間與 `refillAt` 加回延遲，Render 執行緒的選取不知道延遲、沒有額外成本。已結束的區間保留 10 s，延遲在此範圍內調大時重新顯示。字幕 packet 依影音交錯讀入，負延遲超過 Demux 執行緒的預讀時，事件解碼後才以晚到的事件顯示；seek 後正延遲涵蓋的事件若在關鍵幀之前，要到下一個事件才顯示。
- **樣式**：`SubtitleStyle` 隨每次 `render` 傳入，renderer 依格式可行者套用；`FlowLibass` 以 `ass_set_font_scale`（所有事件）與 `ass_set_line_position(100 − sub.pos)`（只有未明確定位的底部事件）實作。

## Subtitle 執行緒

`Flow.Subtitle`（userInitiated，吞吐級，見[執行緒分級](engine.md#執行緒分級)）只在啟用字幕軌時建立：

- **輸入**：字幕軌的 `PacketQueue`（`EngineConfiguration.subtitlePacketCapacity`，低水位 0：取空，或滿時取出一項即喚醒 Demux 執行緒）。Demux 執行緒只在它滿時等待，影音的預讀量不計入它。packet 一到就 `decode`（事件寫入重用的緩衝），事件全部 `add` 給 renderer，並記下各事件的區間（`duration` 為 `nil` 者到下一個事件開始為止）；時鐘之前已結束超過 10 s 的區間在每次預先繪製時移除（見[調整](#調整)）。
- **預先繪製**：依已知事件決定探測時間：沒有事件顯示時跳到下一個事件的開始，有事件顯示時依影片的名目幀率逐幀探測（動畫），並在每個事件邊界探測；沒有已知的後續事件時停止。只繪製到時鐘之後 `overlayLookahead`（預設 0.5 s），結果與上一個不同（`OverlayFrame.image` 不同或改為 `nil`）才寫入 overlay 佇列。
- **serial**：以下情況遞增 serial，從新的起點重新探測，舊 serial 已寫入的項目作廢：
    - **Seek**：新 generation 時 `flush` 解碼器與 renderer，從時鐘的起點探測：exact seek 為目標；keyframe seek 與以 seek 實作的[逐幀](engine.md#逐幀)停在首幀而非目標，故等起點確定（首幀入列，或 Render 執行緒已選到該世代的幀）才探測，期間 `refillAt` 為最小值，Render 執行緒每個 vsync 喚醒它。demuxer 自目標前的關鍵幀重送字幕 packet，並含在該關鍵幀仍顯示、開始得更早的（`Demuxer.seek` 的契約；Matroska 見 [FFmpeg](modules.md#ffmpeg) 的字幕 preroll），涵蓋目標的事件因此重新解碼。執行緒啟動時的第一次則從時鐘位置。
    - **晚到的事件**：開始時間不晚於已探測的時間，從時鐘位置重新探測。
    - **`OverlayTarget` 或[調整](#調整)變更**：`OverlayTarget` 由 `DisplayPlan` 的輸出尺寸與 `geometry.destination` 推得，`DisplayBinding` 在 plan 改變時經 `SubtitlePlayback` 與 `LatestMailbox`（只取最新值，見 [SPSC ring buffer](engine.md#spsc-ring-buffer)）交給 Subtitle 執行緒；未有 plan 前只解碼不繪製。

## 渲染

`FlowLibass` 的 `LibassRendererFactory`（`libass`）接受 `.ass`；只依賴契約與 libass，不依賴 FFmpeg。

- **實例**：每個 renderer 各有一組 libass library、renderer 與 track。`assHeader` 經 `ass_process_codec_private` 成為 track 的樣式；事件行原樣交給 `ass_process_chunk`，時間為捨去到整數的毫秒。`duration` 為 `nil` 的事件先以極長的長度加入，下一個事件到達時結束於其開始；libass 的事件畫過就不能改，故此時清空 track、重送尚未結束的事件。
- **字型**：`attachments` 中 MIME type 或副檔名為字型者在建立 renderer 前交給 `ass_add_font`，script 的 `[Fonts]` 也會取出；其餘經 Core Text 找系統字型，找不到時用 Helvetica Neue，缺字依 Core Text 的 fallback。
- **版面**：frame size 為 `OverlayTarget.size`，margin 為 `video` 以外的部分，字幕排在影片內（不放進黑邊）。
- **重新光柵化**：只在 `ass_render_frame` 回報改變或 `OverlayTarget`、`SubtitleStyle` 改變時，否則回傳同一個 `OverlayFrame`。libass 遇複雜特效單次可達數十 ms，故只在 Subtitle 執行緒預先繪製。
- **沿用**：`ass_render_frame` 即使內容未變也重新排版，故顯示中的事件都不隨時間變化（沒有動畫標籤、不是 Banner、Scroll 效果）且沒有事件開始或結束時，直接回傳上一個結果、不呼叫 libass；`add`、`flush`、時間倒退或 `OverlayTarget`、`SubtitleStyle` 改變時重新呼叫。
- **Overlay 影像**：glyph bitmap 以 premultiplied source-over 合成到 BGRA `CVPixelBuffer`（IOSurface-backed、Metal 相容），每次改變在 CPU 寫一次，之後 GPU 直接取樣（`scripts/zero-copy-allowlist`，計入 `FlowMetrics` 的 `cpuPixelAccess`）。影像寬度為 target 的寬，高度為字幕所在的列數進位到 target 高度的 1/8，以控制 overlay 佇列的記憶體；尺寸因此只有少數幾種，各取自自己的 `CVPixelBufferPool`（最多保留 3 個，閒置 buffer 保留 10 s，字幕間隔內可重用）。

## Overlay 佇列

`OverlayQueue`：Subtitle 執行緒（生產）到 Render 執行緒（消費）的 SPSC ring（`overlayCapacity`，預設 8），項目為（開始時間、`OverlayFrame?`、serial）；`nil` 為清除，項目依開始時間遞增，有效到下一項開始。

- **選取**（`RenderLoop` 的 `OverlayLayers` 以 `OverlaySelector` 選取字幕層，Render 執行緒每 vsync，只在啟用字幕時）：以該次繪製的顯示媒體時間（選幀用的同一個時間）取開始時間不晚於它的項目。丟棄比 `OverlayQueue.serial` 舊的項目，但保留目前的 overlay，直到新 serial 的第一項到達；新 serial 的第一項立即取用（Subtitle 執行緒保證其開始時間不晚於寫入時的時鐘，或就是時鐘即將停住的起點）。overlay 改變時即使幀未變也呼叫 `DisplayPipeline.render`；只有 peek、pop 與原子讀取，不配置、不阻塞，換掉的 `OverlayFrame` 在 Render 執行緒釋放（`CVPixelBuffer` 回到 renderer 的 pool）。
- **補充**：取走項目後剩餘量 ≤ `overlayLowWater`，或顯示時間越過 Subtitle 執行緒公布的 `refillAt`（下一個探測時間 − lookahead／2）時喚醒 Subtitle 執行緒；Subtitle 執行緒因佇列滿而停止時不公布 `refillAt`，只由低水位喚醒。暫停時時間不動，兩者都不發生（PERF-04）；往前[逐幀](engine.md#逐幀)把時鐘停在下一幀，Render 執行緒依該幀的 PTS 選取，越過 `refillAt` 時同樣喚醒，Subtitle 執行緒從停住的時鐘繼續繪製。
- **暫停時的重繪**：Subtitle 執行緒寫入已到期的項目或新 serial 的第一項（seek、作廢）後，以 `RunLoopWakeup`（Render 執行緒 run loop 的 source，`CFRunLoopSourceSignal` + `CFRunLoopWakeUp`，不配置）喚醒 Render 執行緒；vsync 已停時重新啟動，畫完單幀後依[閒置](rendering.md#閒置與停頓)規則再停。
- **交給 runtime**：`DisplayPipeline.render(_ frame: VideoFrame, overlay: OverlayFrame?, for: VSyncTiming)`，值傳遞，不在每個 vsync 配置；載入時有字幕軌，`DisplayBinding.start`（經 `DisplayOutput.bind`）即接上佇列，第一個 plan 就含 `overlay` 步驟，不先建不含它的 pipeline（PERF-02）；之後由 `DisplayBinding.setOverlays` 在控制平面接上或拆下，切換字幕軌前先拆下。接上或拆下時重新編譯 Display Graph：只有接上佇列時 plan 才有 `overlay` 步驟，由 runtime 合成（見[內建步驟](rendering.md#內建步驟)）。含 overlay 的 plan 未準備時（第一次啟用字幕），runtime 先在背景準備，期間沿用舊 pipeline、不合成字幕，準備好才換上（見[編譯](rendering.md#編譯)）；載入時則等準備完成再建第一個 pipeline。runtime 拒絕該 plan 時沿用原 plan（尚無 pipeline 時改建不含 `overlay` 的 plan）、不合成字幕，之後因 target、選項或來源格式的重新編譯也不含 `overlay` 步驟，下次切換字幕軌時再試。
