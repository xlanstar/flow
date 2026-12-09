# Flow Benchmark

> 目標：開發的每個階段都能控制 CPU、記憶體、binary size、pass 數與 zero-copy。
> 效能需求見 [`requirements.md`](requirements.md#perf-效能)；可觀測性見 [`architecture.md`](architecture.md#可觀測性)。

本文件只寫設計、指引與規範。指標、情境、門檻、語料等規格以程式碼為準，不在此重述（見[基礎設施](#基礎設施)）。

## 原則

- **結構以計數驗證**：pass 數、拷貝、配置由 runtime 與 `FlowMetrics` 計數器輸出，以確定性指標完全比對，不靠量測推斷。
- **依雜訊分級**：確定性指標硬性 gate；量測型指標在 gate 機器上比對 baseline 與預算。
- **Minimal 情境為基準**：只含播放所需模組（`Scenario.minimal`）的情境永久保留，用來量測抽象化稅（見[抽象化稅](#抽象化稅)）。
- **單一工具**：量測、baseline、gate、報告全用 [package-benchmark](https://github.com/ordo-one/benchmark)；只報告的[合成](#合成)與 [Shader](#shader) 探針除外。
- **量到的就是發行的**：Playback 情境與 App 共用 composition root；size 以發行設定量測。

## 指標

- **類型與 gate**：
    - 確定性（每次結果相同，如 pass 數、zero-copy 計數器、熱路徑配置次數、binary size）：完全相等或不超過上限。
    - 低雜訊（如每幀指令數、解碼 surface）：對 baseline 的相對回歸。
    - 資料平面配置次數：暫停、EOF（`paused-2160p60-hevc-hdr10`、`ended-1080p24-h264`）須為 0；播放中的每幀次數以預算與對 baseline 的相對回歸 gate，剩餘來源在系統與 FFmpeg 內，只防止增加。
    - 量測（需多次取樣，如 CPU%、footprint、GPU 時間、喚醒、首幀、pacing、能耗）：預算，並對 baseline 的相對回歸；受排程與頻率影響者不比 baseline（見 [CPU](#cpu)、[GPU](#gpu)），雜訊過大者只記錄。
- **命名**：值只能是整數，小數以 `X100` 後綴表示；單位由名稱後綴表示（如 `Bytes`、`Microseconds`），網站依此格式化。指標預設為成本（越小越好），相反者須宣告。
- **歸屬**：分執行緒、分行程的指標以 `threads.<name>.`、`processes.<name>.` 為前綴；`total` 開頭者含外部行程；`environment.` 開頭者為量測狀態，只記錄。

## 類別

依 `scripts/bench.sh` 子指令分類；用法見 `scripts/bench.sh --help`。

- **`size`**：發行產物的大小與主執行檔直接連結、AppKit 不會載入的 dylib 數。確定性 gate，只對 baseline。
- **`micro`**：熱路徑元件與 Graph 編譯。配置次數為確定性，指令數對 baseline，耗時只顯示。每個樣本至少 10 µs、盡量接近 100 µs（量測本身每個樣本約加 0.5 µs），配置次數須逐次呼叫比對者、每次呼叫須從閒置狀態開始者（如 `UnsafeContinuation.resume` 須等 thread pool 閒置）例外。
- **`playback`**：播放情境（見[情境與語料](#情境與語料)）。確定性指標與預算，量測型指標對 baseline。
- **`launch`**：在螢幕上啟動 Flow.app 到首幀（見[暫停、首幀、pacing](#暫停首幀pacing)）。只比預算，不進 baseline；`--record` 追加到 `History/Launch/`。
- **`compete`**：與其他播放器比較。只報告（見[競品比較](#競品比較)）。
- **合成探針**：不經 `scripts/bench.sh`，以 `swift run -c release --package-path Benchmarks Compositing` 執行（見[合成](#合成)）。
- **Shader 探針**：不經 `scripts/bench.sh`，以 `swift run -c release --package-path Benchmarks ShaderBench` 執行（見 [Shader](#shader)）。

## 結構指標

- **CI 測試**：pass 數、zero-copy 與暫停、EOF 不工作是不變式，由 `Packages/Composition/Tests` 的 `StructureTests`（`--traits Metrics`）以出貨的 player 在每次 push 驗證；`playback` 只在真實語料上複核。

### Pass 數

- **一致性**：runtime 回報每幀實際編碼的 pass 數（`PlayerStatistics.display`），須與 `DisplayPlan` 相等（`planPassCount`）。
- **回歸排查**：`DisplayCost` 的每幀讀寫 bytes 估算是 GPU 成本的確定性替代指標，先看它，再看 GPU 時間。讀取量只計各 pass 讀的紋理，不讀輸入的節點不計輸入。

### Zero-copy

- **計數器**：`FlowDiagnostics` 的 `FlowMetrics.Counter`，以 package trait `Metrics` 啟用；Release App 不啟用，呼叫即編譯移除。
- **穩態**：暖機後量測區間內不複製；只為 VideoToolbox pool 暖機後新增的 surface 建立紋理（每個 surface 一次、每平面一個），pool 大小有上限。
- **身分檢查**：解碼輸出的 IOSurface 須等於第一個 pass 取樣紋理的 IOSurface，由 runtime 逐幀檢查，不符的幀數為 `DisplayCounters.surfaceMismatches`。
- **Lint**：`scripts/check-zero-copy.sh`（prek）禁止模組原始碼 CPU 存取像素與 GPU 讀回、上傳；例外須列入 `scripts/zero-copy-allowlist` 並附理由。

## 量測

### CPU

- **以每幀指令數判斷退步**：雜訊低，用來抓抽象化稅；含外部行程的總指令數是 CPU 工作量的相對回歸 gate。
- **CPU% 不比 baseline**：同樣的工作排在 E-core 低頻時 CPU% 可高數倍、能耗反而較低，而每幀指令數不變。故 CPU% 只用於預算，以 P-core 時間佔比解讀其變化。
- **跨行程成本**：VT 硬解在 `VTDecoderXPCService`、合成在 `WindowServer`。PERF-01 須計入 `VTDecoderXPCService`：worker 啟動後出現的 instance 都計入，同名的其他 client 也會算進來，故另記錄 instance 數、其中最早與最晚相對 worker 啟動的啟動時間（`environment.vtDecoder*`）與量測區間的開始時間（`environment.windowStartMilliseconds`）以便歸屬。
- **分執行緒**：分別量測各資料平面執行緒，回歸時定位到階段。

### GPU

- **GPU 時間只記錄**：GPU 依負載調整頻率，同樣的工作在 baseline 間差 20～45%，遠大於可 gate 的門檻，故不比 baseline、也不設預算。
- **以結構 gate**：GPU 工作量以 pass 數（`playback` 的確定性指標）與 `DisplayCost` 的每幀讀寫 bytes（`DisplayGraphTests`）gate；GPU 是否來得及以丟幀、延遲幀（定義見[選幀](architecture/engine.md#時鐘與-av-同步)）的預算 gate。

### 記憶體

- **圖形記憶體分開**：GPU 驅動在行程首次提交 GPU 工作時配置每行程 context，大小取決於用過的 command 類型而非內容，GPU 閒置後才釋放。故 footprint 拆成圖形與非圖形，只 gate 後者；暫停、EOF 情境在 GPU 閒置後量測。
- **解碼 surface 另計**：VT 硬解的 surface 屬於 `VTDecoderXPCService`，不計入本行程 footprint，故以 presenter 持有的 surface 估算解碼 pool。`MTLDevice.currentAllocatedSize` 對同一 surface 的各平面重複計算，不能用來估算。
- **配置次數**：Playback 不用 malloc-interposer（見[基礎設施](#基礎設施)），改以 libmalloc 的 `malloc_logger` 依執行緒計數。Hook 讓每次配置走慢速路徑，故在量測區間之後另開配置區間，不影響量測；引擎執行緒在量測區間未耗 CPU 時（暫停、EOF）必未配置，計為 0，不另開區間。
- **洩漏**：長時間播放 footprint 斜率約為 0；反覆 seek 或開關檔後回到 baseline。

### Binary size

- **量測對象**：發行產物（見[原則](#原則)），即 FlowMac Release archive 的 Flow.app，含主執行檔、各 framework、metallib；不含 `scripts/sign.sh` 產生的 DMG。
- **組成**：主執行檔、`Contents/Frameworks` 與 `Contents/Resources` 的每一項、各 metallib 分別記錄；資源不含 metallib，不重複計算。
- **模組歸屬**：以 link map 依 package 加總，PR 輸出 diff。
- **啟動**：只計主執行檔直接連結、AppKit 本身不會載入的 dylib（`executable.extraDylibCount`，影響 PERF-02）；AppKit 已載入的（如 `Security.framework`）不增加啟動工作，framework 再連結的也不計。AppKit 載入的集合為它在 shared cache 的相依閉包（`dyld_info -dependents`，含 lazy 與 weak 連結）：不需執行，且最接近最小 AppKit App 以 `DYLD_PRINT_LIBRARIES` 列出的；依 macOS 版本而定。Gate 只比數量，替換一個 dylib 不改變數量，故變更連結的 commit 在 review 時對照 size 報告的清單（`executable.extraDylibs`）。直接連結的總數（`executable.dylibCount`）只記錄。

### 暫停、首幀、pacing

- **暫停**（PERF-04）：暫停與 EOF 後不提交、不 vsync，引擎執行緒不耗 CPU、不配置，以確定性指標驗證。
- **首幀**（PERF-02）：
    - 引擎部分：worker 行程內的第一次開檔。行程內讀不到 signpost，故以 player 事件時間拆解，區間與 signpost 對應。
    - 整個 App：`launch` 以 `NSWorkspace` 開檔啟動 Flow.app，從行程建立量到第一個 `Present`（實際上屏，與 ScreenCaptureKit 擷取到的時間相差約 10 ms；新 layer 頭兩個 drawable 的上屏不回報，見[執行緒與元件](architecture/rendering.md#執行緒與元件)），以 `log stream` 讀 signpost 拆解各階段：模組啟用、收到檔案、影片 view 進入視窗、查詢播放紀錄、`Load`、第一次 `Render`；舊版沒有的階段不報告，故 `FLOW_BENCH_APP` 可指向舊版。`warm` 為 App 未執行、檔案快取仍在，即 PERF-02 的 300 ms；`cold` 每次啟動前 `sudo purge` 清除檔案快取（dyld shared cache 仍常駐），時間多在 dyld 與讀檔，預算只防退化；兩者都先暖機一次，讓空的 home 先建立播放紀錄（見 [Baseline 與 Gate](#baseline-與-gate) 的環境）。須螢幕解鎖且視窗可見。可用 `FLOW_BENCH_APP_ARGUMENTS` 做 A/B（見[競品比較](#競品比較)）。
    - 記錄：在 gate 機器以 `scripts/bench.sh launch --record` 追加到 `History/Launch/`，獨立 commit；網站的冷啟動首幀取自此處。超過預算仍記錄，環境無效時不記錄。
- **Seek**：方向鍵式的 exact seek，從指令到目標幀顯示。
- **模組改選**：播放中交替停用、啟用 VideoToolbox，影像解碼器在 libavcodec 與 VideoToolbox 間換用（見[啟用與停用](architecture/modules.md#啟用與停用)），量從設定 `modules.disabled` 到新世代首幀顯示，與其間同一幀停留最久的時間。換用時時鐘停住，故依播放位置改選；位置離關鍵幀 1 s 以上，每次從前一關鍵幀解碼的長度固定。
- **Pacing**：由實際顯示時間計算 jitter、cadence 中斷與丟幀。Offscreen 以 GPU 完成時間代替：準時的幀在其 vsync 顯示，遲到的延到下一個刷新。
    - **Jitter**：以整數個刷新為準，3:2 cadence（23.976p 於 60 Hz）為 0；重複或略過的幀仍是整數個刷新，不計入。
    - **Cadence 中斷**（`cadenceBreaks`）：內容在該顯示器的 cadence 為每幀 p/q 個刷新（q 為 1 或 2、與幀率差 1% 內，同 [display-resample](architecture/engine.md#時鐘與-av-同步)），每幀須顯示 ⌊p/q⌋ 或 ⌈p/q⌉ 個刷新、連續 q 幀合計 p 個（2.5 為 3、2 交替）；重複、略過的幀各計一次。`video.sync` 為 `audio` 時，119.88 fps 於 120 Hz 約每 8 s 重複一幀（20 s 內 2～3 次），display-resample 為 0。虛擬 vsync 晚醒時略過刷新（見[基礎設施](#基礎設施)），故不是確定性指標，以小預算 gate；計算由 `PlaybackWorkloadTests` 測試。

## 情境與語料

- **情境**：每個情境是一種使用狀態（開檔、播放、暫停、seek、模組改選、EOF），只為量測型指標而設；名稱為 `狀態-解析度幀率-編碼[-sw][-變化]`（如 `play-1080p24-h264-ts`），硬解為預設、軟解標 `sw`，變化只寫與基準情境不同之處；結構不變式與取樣器的正確性寫成測試（見[結構指標](#結構指標)、`FlowSamplingTests`）。PERF-01、PERF-02、PERF-04 各有情境，新增 PERF 需求須附情境。
- **隔離**：每次 iteration 在新的 worker 行程從建立 workload 開始（見[基礎設施](#基礎設施)），只量暖機與操作之後的區間；取樣與配置在量測區間外。
- **語料**：列於 `Benchmarks/Corpus/corpus.json`，影片不入庫；情境使用 `generated` 項。
    - `generated`：`scripts/make-fixtures.sh --bench` 生成的固定碼率雜訊影片。
    - `url`：真實影片，授權須允許使用（如 Blender 開放電影的 CC-BY）；`scripts/fetch-corpus.sh` 下載到 `Benchmarks/Corpus/.cache/`，與 `sha256` 不符即刪除，`sha256` 改變時重新下載。新增時 `sha256` 填 null，以 `--print-sha256` 取得後記錄。
- **覆蓋**：每種狀態只用一種內容，各內容分攤：
    - 1080p H.264 8-bit SDR 23.976p（常見內容：3:2 cadence、GOP 最長 10 s）：Minimal 情境、EOF、seek、模組改選
    - 4K HEVC 10-bit HDR10 60p（最重內容）：PERF-01、PERF-02、PERF-04
    - 1080p H.264 8-bit SDR 119.88p（補幀的輸出）：120 Hz 的同步情境
- **同步情境**：`video.sync` 的兩種模式（見[時鐘與 A/V 同步](architecture/engine.md#時鐘與-av-同步)）。Minimal 在 60 Hz 為 display-resample 的 3:2，同樣以 `cadenceBreaks` gate；`play-1080p24-h264-sync-audio` 為同一片以 `audio` 播放，對照其成本。`play-1080p24-h264-120hz`（每幀 5 個刷新，link 為 24 Hz）與 `play-1080p120-h264-120hz`（119.88 fps，補幀的輸出，每幀 1 個刷新）的虛擬顯示器為 120 Hz，量測 20 s 以 `cadenceBreaks` 驗證不重複幀；暖機涵蓋鎖定前的 1 s。
- **格式情境**：解碼路徑不同的編碼或容器另立情境，與 Minimal 情境對照成本；如 `play-1080p24-prores`（1080p ProRes 422 Proxy，每幀皆為關鍵幀、VideoToolbox 輸出原生的 16-bit `p216`）、`play-1080p24-h264-sw`（Minimal 的內容不載入 `FlowVideoToolbox`，由 libavcodec 軟解；每幀在 CPU 寫入一次，不 gate `cpuPixelAccess`）、`play-1080p24-h264-ts`（同一片 remux 成 MPEG-TS，Demux 執行緒把 Annex B 改為長度前綴）、`play-1080p24-h264-ac3`（同一片的音訊換成 AC-3 5.1，解碼後降混為立體聲）、`play-1080p24-av1`（同樣的內容編為 AV1，由 VideoToolbox 硬解；沒有 AV1 硬解的晶片略過；VideoToolbox 的 pool 偶爾在量測中多配置一個 buffer，`poolMiss`、`surfaceAlloc` 只有預算）、`play-1080p24-av1-sw`（同一片不載入 `FlowVideoToolbox`、載入 `FlowDav1d`，由 dav1d 軟解；同 `play-1080p24-h264-sw` 不 gate `cpuPixelAccess`）、`play-1080p24-av1-sw-grain`（同上加 film grain，dav1d 在 CPU 套用）。
- **模組情境**：選用功能以 Minimal 的內容加上該功能的輸入另立情境，與 Minimal 情境對照成本；如 `play-1080p24-h264-movtext`（1080p 片 remux 加 mov_text 字幕軌，每 2 s 一句，經 `FlowLibass` 繪製）、`play-1080p24-h264-mkv-ass`（同一片 remux 成 Matroska、同樣的字幕為 ASS 軌，對照 Matroska demux 與 ASS 解碼）、`play-1080p24-h264-invert-node`（`main` 掛一個 `InvertNode`，3 個 pass：來源到 `MAIN`、節點、`scale` 到 target，對照多 pass 與暫存紋理）、`play-1080p24-h264-frame-node`（`render.frame-nodes` 一個節點，其 runtime 為轉送輸入的 `MockFrameRuntime`：解碼器寫入根佇列、Frame Graph 的 task pull 段寫入 `FrameQueue`，對照 Frame Graph 本身的成本；Frame Graph 的 task 在 cooperative pool 的執行緒執行，其 CPU 計入 `threads.other` 與整個行程的指令數，配置不計入 `engineThreadsMallocsPerFrame`）、`play-1080p24-h264-lanczos-4k`（加載 `FlowEffects`，`render.scale` 為 `auto`，以 Lanczos 在 sigmoid 光升到 4K 輸出，2 個 pass）、`play-2160p60-hevc-hdr10-bt2390`（`play-2160p60-hevc-hdr10` 改由 Graph tone mapping，`render.tonemap` 為 `bt2390`、headroom 4，輸出 `rgba16Float` extended linear，仍為 1 個 pass；compositor 無法 tone map 時 `auto` 即走此路徑，故同受 PERF-01 的預算）。overlay 在 CPU 繪製、其 surface 隨字幕尺寸增減，只 gate 影像的 zero-copy 與 pass 數。

## 基礎設施

- **規格來源**：
    - 指標：`Benchmarks/PlaybackWorkload/PlaybackMetrics.swift`、`Benchmarks/Launch/LaunchMetrics.swift`、`Benchmarks/Compete/CompeteMetrics.swift`、`FlowMetrics.Counter`
    - 情境：`Benchmarks/PlaybackWorkload/Scenario.swift`、`Benchmarks/Launch/Benchmarks.swift`、`Benchmarks/Compete/Benchmarks.swift`
    - 門檻：`Benchmarks/Thresholds/`（預算）、`Scenario` 與 `PlaybackMetrics`（對 baseline）、`Benchmarks/Micro/Benchmarks.swift`、`Benchmarks/Size/Benchmarks.swift`
    - 語料：`Benchmarks/Corpus/corpus.json`，欄位見 `Benchmarks/Support/Corpus.swift`，由 `scripts/fetch-corpus.sh` 驗證
    - 環境檢查：`Benchmarks/Support/Environment.swift`
    - 指令與環境變數：`scripts/bench.sh --help`
    - `History/` 格式：`scripts/bench/summarize.jq`
- **獨立 package**：`Benchmarks/` 為獨立 SwiftPM package，不進 App；package-benchmark 只用於此，不隨 App 發行，授權列於 `THIRD_PARTY_NOTICES.md`。
- **單一入口**：一律經 `scripts/bench.sh`，它處理建置、plugin sandbox、malloc-interposer、Micro 的多個行程、重跑與 baseline；直接使用 plugin 時參照腳本的參數。
- **行程**：package-benchmark 每個 benchmark 各啟動一個行程。Playback 的每次 iteration 再各由一個 `PlaybackWorker` 行程執行，heap、生命週期峰值與首次使用成本只屬於該次 iteration；同一行程連跑時，前幾次留下的 heap 使 footprint 高約 30%，中位數在重複量測間差到 14%。`PlaybackWorker` 與 `Playback` 建置在同一目錄。
- **Playback 以前景 App 角色執行**：沒有 App 角色的命令列行程中，default 以上的 QoS 優先權相同，Render 不比解碼優先。故 worker 把行程設為前景 App，使各執行緒優先權與在最前的 Flow.app 相同，未生效即環境無效。Micro 的量測執行緒為 default，不受影響。
- **Playback 不用 malloc-interposer**：它與 AVAudioEngine、Foundation 的釋放衝突，故 Playback 另行建置，配置次數改由 `MallocCounter` 計數（見[記憶體](#記憶體)）。也不用 package-benchmark 的內建指標：它們量的是 benchmark 行程，不是 worker。
- **統計**：Playback 與 `StructureTests` 經 `PlayerAPI.statistics` 讀取幀數、pass 數與解碼 surface，與前端同一條路（見[統計](architecture/player-api.md#統計)）；GPU 時間百分位與 pacing 需要逐幀時間，取自 `OffscreenPresenter`。
- **`OffscreenPresenter`**：Playback 不依賴螢幕，以虛擬 vsync（60 Hz，輸出 1080p，情境可另訂刷新率與尺寸）渲染到 IOSurface，由 benchmark 自行註冊；callback 間隔如實際的 display link 取最接近核心所選幀率的整數個刷新；第一次 commit 前如 `MetalLayerPresenter` 的第一幀 timer 立即觸發、不對齊刷新（見[執行緒與元件](architecture/rendering.md#執行緒與元件)），之後時間戳在 presenter 建立時固定的刷新格線上（重啟 timer 不改相位，如硬體 vsync），timer 晚醒時略過刷新；Micro 的 `Metal4DisplayPipeline.render` 用它的無 vsync 模式，`Metal4DisplayPipeline.render.node`（`main` 掛一個 `InvertNode`，3 個 pass）另量多 pass 每幀的配置，`render.node.timed` 為同一 plan 在統計被讀取時逐幀量各 pass 的 GPU 時間。它以完成通知回報顯示，故每幀都量 GPU 時間（見 [DisplayRuntime](architecture/rendering.md#displayruntime) 的計時）；`MetalLayerPresenter` 的抽樣路徑由 `Metal4DisplayPipeline.render.sampled` 經 `SampledRenderProbe` 量測。`CAMetalLayer` drawable 與合成成本不同；只有 `launch`、`compete` 與合成探針在螢幕上量測。
- **Micro 的內部熱路徑**：模組內部型別經模組以 `@_spi(Benchmark)` 開放的 probe 量測，簽名只用契約型別（見[公開範圍](architecture/packages.md#公開範圍)）。probe 只在 `Metrics` trait 編譯，App 不含；它只呼叫出貨的型別，熱路徑的程式碼與 App 相同。

## Baseline 與 Gate

- **Baseline 只在本機**：package-benchmark baseline 只供本機 gate，不入庫；入庫的是 `History/`。本機 baseline 須是 `History/` 最新紀錄，否則只比 `Thresholds/`；換機器、升級 macOS、重新 clone 或拉到新紀錄後先跑 `baseline`。
- **gate 機器**：M4 Max（baseline `m4-max`）；PERF 需求以此機器驗收。
- **環境**：結果只在環境檢查通過時可比較；檢查未通過即中止量測，不記錄為 baseline 或 `History/`。Offscreen 不依賴螢幕，螢幕狀態只記錄。
    - Size 以外的每個 target 的每個 benchmark 開始前與結束後各檢查一次；thermal state 不是 nominal 即中止，不等待降溫，避免連續量測與建置的餘熱影響後段結果。Size 為確定性指標，不受溫度與排程影響，不做環境檢查。
    - 行程不得被降級：`taskpolicy` 與 `ProcessType` 不是 `Interactive` 的 launchd 工作，會把行程與子行程所有執行緒的優先權壓到 default QoS 以下。
    - 不讀本機的設定與快取：`scripts/bench.sh` 只以必要的環境變數執行 benchmark，home（`HOME`、`CFFIXED_USER_HOME`）指向每次量測重建的空資料夾；經 LaunchServices 開啟的 Flow.app 與競品沿用此環境，故不讀 `settings.json`、播放紀錄、安裝的模組、快取與使用者 shell 的變數。user defaults 在 cfprefsd，不隨 home 改變：Flow 的在 `launch`、`compete` 期間移開、結束後還原；系統全域的（如語言）照常讀取。Metal 的 shader 快取在系統的使用者快取資料夾，不受影響。
    - 預設音訊輸出須為內建（`playback`、`launch`、`compete`）：藍牙、AirPlay、USB、aggregate 等裝置改變音訊啟動時間與 IO 週期，如藍牙耳機的 `AudioStart` 約 270 ms。
- **判定**：
    - 確定性指標：對 `Thresholds/` 與 baseline 都須相等。
    - 預算：`Thresholds/` 的 p90 為絕對上限，手寫，不用 `thresholds update`。需求的數字（如 PERF-01、PERF-02）照寫；其餘至少為 `History/` 中最差 p90 的 1.2 倍（配置次數）或 1.5 倍（CPU%、wakeup、延遲），進位到整齊的值。
    - 量測型指標：多次取樣比中位數，超過門檻且重跑仍超過才失敗；Playback 的門檻至少為 `History/` 紀錄間中位數最大變化的 1.5 倍；seek 只比首幀 p90，p50 在紀錄間變化過大。
    - Micro：指令數在行程間的差異遠大於同一行程的樣本間，故每個 benchmark 跑 5 個行程、與其他 benchmark 輪流，以指令數 p50 居中的行程比對 baseline；`Thresholds/` 須每個行程都符合。
        - 指令數門檻至少為雜訊的 3 倍、取整數百分比，熱路徑至少 1%，每次呼叫都經配置或系統框架者至少 2%。雜訊為程式未變時重跑 `micro` 的各行程中，任取兩組 5 個行程、其居中值之差的 p99.9。
        - 配置佔比大者雜訊大：libmalloc 依位址查 zone 與 region，指令數隨行程的 heap 佈局而變，如 `PictureOrder.parse.*` 各行程差到 9%（`posix_memalign` 加 `free` 為 1666～2053 個指令，只查 `malloc_size` 為 705～982）。
        - 配置次數：熱路徑每個百分位都比 baseline；依設計配置者與旁有 Swift task 者只比到 p90，因 Metal 與 task 在少數樣本多配置一兩次，p99 以上依行程而異。
    - 雜訊底線併入各 metric 的百分比：package-benchmark 的 relative 與 absolute 任一超過即失敗，無法取 max。
    - 不 gate 的 metric 須明列空門檻：package-benchmark 對未列者套預設門檻。
- **更新 baseline**：`scripts/bench.sh baseline`，`History/` 獨立 commit，須經 review。只記錄、不 gate；工作目錄須乾淨（Markdown 除外），`--allow-dirty` 才記錄未提交的變更。同一個乾淨 commit 與工具鏈上、通過 gate 的完整 `last-run` 直接沿用，不重新量測；`--fresh` 全部重新量測。記錄完成前本機 baseline 不參與 gate。
- **`History/` 格式**：變更須以 jq 遷移既有紀錄，並同步 `website/src/lib/benchmark/`。

## 抽象化稅

抽象化稅與功能成本分開計算：

- **抽象化稅**：功能不變的抽象化或重構的成本，嚴格 gate。每個 PR 須符合（門檻見[基礎設施](#基礎設施)）：
    - Minimal 情境以其 baseline 為下限：pass 數、拷貝數、熱路徑配置次數不變，每幀指令數不超過 +2%。
    - binary size（`totalBytes`）不超過 +50 KB。
    - 啟動時載入、AppKit 本身不會載入的 dylib 數不變（見 [Binary size](#binary-size)）。
- **功能成本**：新功能本身需要的程式碼與函式庫，記錄並經 review，不受 `size` 的 gate 阻擋（見[功能成本](#功能成本)）。不使用該功能的既有情境仍須符合抽象化稅。
- **每次發行**：發行前 review `totalBytes` 與前一版的差異（見 [release Skill](../.agents/skills/release/SKILL.md#2-發行)）。

新步驟或模組須附情境。例外：只在既有 pass 內加逐像素運算、pass 數與 `DisplayCost` 不變的步驟（如色彩調整），以 `DisplayGraphTests` 驗證，不另立情境：這類步驟的成本小於 GPU 時間的雜訊（見 [GPU](#gpu)），量不出退步。

外部模組（見[外部模組](architecture/modules.md#外部模組)）的 C ABI 以 Micro 的 `SyntheticDecoder.decode.direct` 與 `.cABI` 比較：同一個解碼器（測試模組的 C 解碼器與其 Swift 版，皆推出重用的 pixel buffer）直接註冊與經 adapter 時每個 packet 的指令數，配置次數皆為 0。Display Graph 節點以 `Metal4DisplayPipeline.render.node` 與 `.cABI` 比較：同一個 invert（`InvertNode` 與測試模組以 Objective-C 寫、用同一 kernel 的節點）直接註冊與經 adapter 時每幀的指令數，配置次數相同；M4 Max 上經 adapter 每幀約多 290 條指令（+0.5%）。

### 功能成本

功能 commit 超出 `size` 的 gate（`totalBytes` 或 `executable.extraDylibCount`）時：

1. 在 commit message 記錄增量與已做的縮減。增量為各 package 的 symbol（`modules.*`）、`totalBytes` 與新增的 dylib（size 報告的 `executable.extraDylibs`），以 `scripts/bench.sh compare size` 對照 baseline；縮減如資料平面以外改以 `-Osize`、`-disable-reflection-metadata`（見[最佳化等級](architecture/packages.md#最佳化等級)）、拿掉用不到的元件。
2. `micro`、`playback` 通過 gate 且 review 接受後重新記錄 baseline（見 [Baseline 與 Gate](#baseline-與-gate)），之後的 PR 以它計算抽象化稅。

可再縮減的選項記在 roadmap，不阻擋該 commit。

## 競品比較

- **目的**：同一台機器、同一支影片，比較 Flow.app 與 IINA、mpv、VLC 的實際播放成本；QuickTime Player 功能少得多，僅供參考。競品與螢幕不受控，只報告，不 gate、不進 baseline。
- **記錄**：major、minor 發行前（見 [release Skill](../.agents/skills/release/SKILL.md#2-發行)）以 `scripts/bench.sh compete --record` 追加到 `History/Compete/` 並更新 [`compete.md`](compete.md)，兩者一起獨立 commit。結果不可比較時（環境不符、視窗未放好、沒有 Flow 結果）拒絕記錄。
- **公平**：各播放器以相同條件播放：VideoToolbox 硬解、不讀使用者設定、不續播、同一視窗大小且在最前。VLC 的視窗另含控制列，影像區域同其他播放器；QuickTime Player 無法略過使用者設定，開檔後以 AppleScript 開始播放（需「自動化」權限）。
- **隔離**：每次播放獨立的影片副本，不還原也不保存視窗，結束後還原使用者的視窗設定與為略過首次啟動對話框而暫改的設定；QuickTime Player 在沙盒內，不還原。
- **GPU**：每行程 GPU 時間與整機使用率都從 IORegistry 讀取，不需 root；`WindowServer` 的 CPU 需 root，不量。
- **判讀**：以總指令數與能耗比較工作量；CPU%、GPU% 受排程與頻率影響（見 [CPU](#cpu)）。[`compete.md`](compete.md) 的 GPU 含 `WindowServer`（整個螢幕的合成），因為播放器的畫面多由它以 GPU 合成。QuickTime Player 的行程不用 GPU、記憶體不含 GPU context，其 Y'CbCr 畫面由顯示硬體直接疊合，`WindowServer` 也不用 GPU（見[合成](#合成)）。
- **A/B**：`FLOW_BENCH_APP_ARGUMENTS` 對 Flow.app 加啟動參數（user defaults），比較開關兩側；`compete` 與 `launch` 皆適用，不得與 `--record` 並用。

## 合成

`Benchmarks/Compositing` 量測影像由 `WindowServer` 以 GPU 合成或由顯示硬體直接疊合（direct compositing）；只報告。用法見 `main.swift` 開頭。

- **模式**：合成幀經 `AVSampleBufferDisplayLayer`（依像素格式、尺寸、幀率、色彩、疊加層、時序組合）；Flow 引擎播放於探針的視窗，視窗結構可換（`--engine`）；Flow.app 以不同啟動參數播放（`--app`）；只量各行程 GPU（`--idle`）。
- **判定**：`WindowServer` GPU 時間。直接疊合時與畫面靜止相同（M4 Max 約 0.07%）。`AVVideoPerformanceMetrics.numberOfFramesDisplayedUsingOptimizedCompositing` 只計 SDR，且影片上有透明標題列時仍計數，只作參考。探針行程的 CPU、GPU 增加表示 layer 在行程內轉換格式。
- **全螢幕**：M4 Max 14 吋全螢幕（瀏海下 3024×1898）時，SDR 8／10-bit 直接疊合，Metal HUD 顯示 Direct；HDR10（EDR）的 `WindowServer` GPU 亦約為 0，但 Metal HUD 顯示 Composited；SwiftUI 視窗、透明標題列與統計 OSD 不妨礙，選單列滑出時暫時改為 GPU 合成。10-bit 的通道順序見[輸出色彩](architecture/rendering.md#輸出色彩)。
- **隔離**：全螢幕黑色背景視窗蓋住其他 App；每個情況跑多輪，取 `WindowServer` 最低的一輪，因為其他 App 只會增加它。每次啟動後第一輪偏高，不採用。

## Shader

`Benchmarks/ShaderBench` 量測 display pass 與 `FlowEffects` 節點每幀的 GPU 時間，並比對輸出偏移；只報告。用法見 `main.swift` 開頭，案例見 `Cases.swift`。

- **與出貨相同**：每個案例以 `DisplayGraph` 編譯 plan，經 FlowMetal 的 `ShaderProbe` 以出貨的 `DisplayEncoder` 畫到 IOSurface target，sampler 節點同樣連結進內建 pass。其他模組的節點以公開型別加入案例，模組內不寫 benchmark 程式碼。
- **量測**：合成來源含漸層、細節與雜訊，不讓平坦平面被壓縮或快取；暖機 300 ms 讓 GPU 升頻，每個 command buffer 畫約 4 ms 的幀，以其 GPU 時間除以幀數。每幀等前一幀完成，單 pass 與多 pass 的案例才可相比。
- **Redraw**：`redraw.` 開頭的案例第一幀之後只執行 `redrawPasses`（ADR 25），與不含前綴的同一案例比較。
- **稀疏送出**：`--gap-ms N` 不暖機、每 N ms 送出一幀，量 GPU 降頻時的時間，如暫停時更新字幕。
- **節點成本**：計時以整幀為單位，節點成本為與只差該節點的案例之差，如 `scale.lanczos.1080p-up-2160p` 對 `display.nv12.1080p-up-2160p`。
- **輸出偏移**：`--out` 保存每個案例的 target，`--reference` 與之比較 code value 的最大差、平均差、PSNR 與不同的像素數，確認改寫 shader 後畫面不變或偏移在預期內。target 由 `ShaderBench` 讀回，模組原始碼不讀回（見 [Zero-copy](#zero-copy)）。
- **A/B**：`ab.py` 對兩個 build 逐案例交替執行數輪，各取最低值比較，抵消 GPU 時脈與其他負載；`--out` 輸出 Markdown 表供 PR。
