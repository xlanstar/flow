# Flow 實作計畫

> 依目前 `main`。接手前先讀 [`AGENTS.md`](../AGENTS.md)、[`docs/architecture.md`](../docs/architecture.md)、[`docs/requirements.md`](../docs/requirements.md)。

## 策略

- 架構與設計正確為原則，不能違反；效能優化先不做。
- 發現不正確的架構或設計時，先調整到正確再擴展功能：盤點結果排在「下一步」對應的功能之前，每項附測試；資料面的抽象用泛型與 `InlineArray`，不用 existential。
- 先寫最基本的核心跟框架，做出輕量的 Minimal 播放器。
- 接著逐步擴展核心，逐步抽象化，同時保持高效與省資源。
- 每一步都以 Benchmark 防止效能變差，不主動優化；成本分兩類（見[抽象化稅](../docs/benchmark.md#抽象化稅)）：
    - **抽象化稅**（gate）：功能不變的抽象化或重構。Minimal 情境的 pass 數、拷貝數、熱路徑配置次數不變，每幀指令數 ≤ +2%，binary size ≤ +50 KB，啟動時載入、AppKit 未載入的 dylib 數不變。
    - **功能成本**（記錄並 review，不受 50 KB 限制）：新功能本身需要的程式碼與函式庫。功能的 commit 記錄增量與已做的縮減，review 接受後重記 size baseline；可再縮減的選項列於[功能成本](#功能成本)。不使用該功能的既有情境仍須守住抽象化稅。發行前檢視與上一版的 `totalBytes` 差。
- FlowAudioToolbox 比較後面再做。

---

## 下一步（建議順序）

1. **暫緩**（Minimal 收尾時延後）
    - 發行 CI：`references/ci.md` §2 的 secrets 已全部設定，`release.yml` 尚未在 CI 跑過。v0.1.0 在本機以 `scripts/build.sh`、`scripts/sign.sh` 建置並 notarize，依 `release.yml` 的步驟手動建立 GitHub Release、更新 tap 並以 `wrangler` 部署網站；下次發行確認 CI 全程通過。
    - Launch 紀錄：`launch --record` 的 `cold` 須 `sudo purge`，無終端機時無法輸入密碼，v0.1.0 與 PERF-02 通過後（`d463992` 起，`warm` p90 約 286 ms）都未記錄，`cold` 也未重量；在終端機執行 `scripts/bench.sh launch --record` 後獨立 commit `History/Launch/`。
2. **逐步擴展**（每項附情境與 plan golden，守住抽象化稅）
    - PLAY-04 其他容器與軟解：已勾選（見[解碼策略](../docs/architecture/engine.md#解碼策略)）；剩以下有需求時再加的項目。
        - alpha 排列（HEVC with alpha、ProRes 4444）：顯示 alpha 須先決定合成背景（黑、棋盤格或透明視窗，見[幀排列](architecture.md#內建步驟)），屬產品決策，未定前暫緩；alpha 一律捨去，畫面視為不透明。
        - 12-bit H.264：libavcodec 解到既有的 12-bit 排列即可，但 Homebrew 的 x264 只有 8／10-bit，無法產生可重現的樣本，故 `FFmpegVideoDecoder` 先回 `.none`；有樣本來源後開放並加 FormatMatrix 情境。
        - Theora（Ogg）未啟用：需另讀 identification header 的色度格式，少見。卡在樣本：Homebrew ffmpeg 沒有 libtheora 編碼器，`scripts/make-fixtures.sh` 無法在任何機器（含 CI）重現 Theora 樣本；有可重現的來源（如 ffmpeg 內建的編碼器或可下載的固定樣本）後再做。
    - PLAY-16 passthrough：契約、選擇與切換、`audio.passthrough`、IEC 61937 封裝與 `FlowCoreAudio` 的 HAL 獨佔輸出已完成（見 [Passthrough](../docs/architecture/audio.md#passthrough)），剩實機驗證（見[待實機驗證](#待實機驗證)）；通過後勾選 PLAY-16、在設定視窗加回開關，並在 `CHANGELOG.md` 記下已驗證（拿掉「實驗性」）。
    - 節點模型重構（設計見[節點類型與參數](architecture.md#節點類型與參數)、[節點](architecture.md#節點)）：依序進行，每步全部測試通過才 commit，完成的段落搬到 `docs/`。
        1. **補契約**：已完成（見[節點類型與參數](../docs/architecture/rendering.md#節點類型與參數)）；`NodeType.update` 與 `NodeContext.arguments` 已在契約，由第 2 步接上。
        2. **核心的 Display 實例**：已完成（見[節點類型與參數](../docs/architecture/rendering.md#節點類型與參數)）。
        3. **使用者 shader 改為類型**：已完成（見 [UserShaders](../docs/architecture/modules.md#usershaders)、[settings.json](../docs/settings.md#settingsjson)）；`ModuleFileList` 以模組註冊，沒有節點的 Display 項目不論有無影像都列在統計。
        4. **清理**：已完成；排序、統計與逾時 bypass 只依實例，核心契約與 MCP `statistics` 不再有使用者 shader 的專屬欄位。
        5. **每 plan 的節點狀態**：已完成（見 [Hook Points](../docs/architecture/rendering.md#hook-points) 的參數、[外部模組](../docs/architecture/modules.md#外部模組)）；`configure` 回傳 `NodeTextures.state`，值改變時 plan 相同也建新 pipeline，ABI 為 `display.node.state`。
        6. **外部 Property**：已完成（見[外部模組](../docs/architecture/modules.md#外部模組)）；`register_property` 收 JSON，`FlowComponentRegistry_r2`，Swift 與 Rust SDK 為 `PropertyDescriptor`。
        7. **外部 `NodeType`**（Display）：已完成（見[外部模組](../docs/architecture/modules.md#外部模組)）；`register_node_type` 收 `FlowNodeType`，`make` 經 `FlowNodeSink.add_display_node` 交出節點，`FlowComponentRegistry_r3`，Swift 與 Rust SDK 為 `NodeType`。
        8. **外部 sampler**：已完成（見[外部模組](../docs/architecture/modules.md#外部模組)）；原型確認 `flow-module build` 編出的 metallib 可連入 `flow_display`，`FlowMetal4Sampler`（`display.sampler.metal4`），pipeline 以 `Metal4SamplerNode.functionKey` 快取，Swift 與 Rust SDK 為 `Metal4SamplerNode`。
        9. **外部 Frame Graph 節點**：已完成（見[外部模組](../docs/architecture/modules.md#外部模組)）；`frame.node`、`frame.node.metal4`，`FlowNodeSink_r2.add_frame_node` 交出 `FlowFrameNode`，`prepare` 的輸出先填成輸入；Swift SDK 為 `NodeType.graph`、`RenderNode`、`FilterNode`、`Metal4FilterNode`，Rust 為 `NodeGraph` 與 `EntryNode::Filter`。
    - 第三方模組（MOD-01～06，設計見[外部模組](architecture.md#外部模組)）：依序進行，各階段附測試；完成的段落在同一個 commit 搬到 [`docs/architecture/modules.md`](../docs/architecture/modules.md#外部模組)，使用者可見的記入 `CHANGELOG.md`。
        1. **前置**：已完成（R32，`DisplayRuntime.supportedSteps`，見 [Runtime 介面](../docs/architecture/rendering.md#runtime-介面)）。
        2. **ABI 0 與載入**（MOD-01）：已完成（見[外部模組](../docs/architecture/modules.md#外部模組)）。
        3. **SDK 與 `flow-module`**（MOD-02、MOD-05）：已完成（見 [SDK](../docs/architecture/modules.md#sdk)、[模組開發](../docs/module-sdk.md)）；SDK 已同步到 `flow-module-sdk` 並打 `0.1.0`。
        4. **安裝與 UI**（MOD-03、MOD-06）：已完成（見[安裝](../docs/architecture/modules.md#安裝)、[復原](../docs/architecture/modules.md#復原)）。
        5. **Community Modules**（MOD-04）：已完成（見 [Community Modules](../docs/architecture/modules.md#community-modules)）；清單尚無模組。
        6. **補齊能力**：audio output、字幕 renderer、UI（`NSView *`）、`metal4` 節點（C ABI、SDK、經 player 的端到端、Micro 與 shader 的編譯已完成，見[外部模組](../docs/architecture/modules.md#外部模組)）、`player` 的 JSON 與 event；Frame Graph 的節點已由節點模型重構完成（第一個使用者為 Anime4K 的模式選擇，見下方「官方模組」）。
        7. **Display（`x-` capability）**：presenter、display 與 image runtime（`FlowPlan`、`display.step.*`、`runtime_interface`）、frame runtime；以測試模組的 runtime 與 presenter 畫出 golden 驗證，Micro 量 frame runtime 每幀的 continuation。
        8. **多語言 SDK**（見 [SDK 與工具](architecture.md#sdk-與工具)）：`SDK/abi`、副本同步、layout 快照與只追加的檢查、conformance 規格（`SDK/conformance/SPEC.md`）、情境與 `flow-module test`、`flow-module` 的多語言 `init`／`build` 與 runner 隨 `flow-module` 發行已完成（見 [SDK](../docs/architecture/modules.md#sdk)）；Rust SDK（`SDK/rust`）的 5 種媒體元件、`metal4` 節點、SPEC 範例與 crates.io 的發布流程已完成（見 [SDK](../docs/architecture/modules.md#sdk)）；header 偏向 Swift 或不利綁定的設計記到第 9 步，不在此改 ABI。
        9. **凍結 ABI 1**：處理第 8 步記下的項目（Rust SDK：整數常數為無型別的 `#define`，綁定須各自對應所填欄位的型別，如 `FLOW_CHROMA_*` 為 `uint8_t`、`FLOW_TRACK_*` 為 `int32_t`；`passthrough_format` 的 `output->passthrough` 須有效到 `destroy`，SDK 只得為每個名稱保留一份）；`AudioFormat` 補上 PLAY-04 所需的欄位（見「核心介面與設計待辦」）、`flow_module.h` 補上 ABI 0 之後的排列（`gbrp` 等）的常數、場序與時間格線（`FlowVideoFormat.field_order`、`time_grid`，`FlowVideoFrame` 的場序與重複場數；ABI 0 的外部解碼器的幀為逐行，外部 demuxer 沒有 `timeGrid`）後凍結，各 SDK 1.0.0；`x-` 的部分穩定後去掉前綴。`scripts/bench.sh launch` 量已安裝 N 個模組，超出 PERF-02 預算時做延遲載入。
    - 官方模組（`github.com/xlanstar/flow-modules`，設計見[官方模組](architecture.md#官方模組)）：依序進行；第 1～4 步在凍結 ABI 1 之前完成，發現的 SDK 問題記到「第三方模組」第 9 步。
        1. **建立 repository**：本機已建立並含歷史，尚未推送；CI 對 Flow 的 `main` 建置，故先推送 Flow。
        2. **Anime4K**（`dev.lanstar.anime4k`）：已完成，官方 12 種組合為一個節點類型的 `mode` 與 `quality`；CNN 分橫帶執行、每個執行緒以 Winograd 一次算兩列，中間紋理在 1080p 放大到 2160p 為 17～40 MB。未在 Flow.app 實際播放。
        3. **CI**：已完成（`scripts/check.sh`，CI 與本機共用），未在 GitHub 執行過；SDK 0.3.0 發行後在 matrix 加上已發行的 SDK。
        4. **發布**：待 Flow 與 SDK 發行新版（0.1.0 沒有 Display 節點），之後發 release 並加入 `community/modules.json`；同時在清單與官網標示官方模組。
        5. **ArtCNN**（`dev.lanstar.artcnn`）：已完成，C4F16、C4F32 與其 DS、DN；1080p 放大到 2160p 在 M4 Max 每幀 2.8 ms、11.5 ms。未在 Flow.app 實際播放，也未在其他晶片量測。
        6. **補幀**（AI-04）：原型（DistilDRBA v2_lite，Metal kernel、半精度）證實即時可行：M4 Max 的 1080p 每張合成幀 2.0 ms，24 → 60 fps 約佔 GPU 10%（滿頻），記憶體 109～148 MB；依算力推算 M4 約 40%、M1 約 61%。以抽掉的幀比對時，畫質在 10 個情境中有 8 個不如 RIFE 4.22 lite（推算約佔 38%）。下一步：以同一組 kernel 移植 RIFE 4.22 lite，兩者在實際播放中以眼睛比較後選定；之後設計[時間窗與改幀率](architecture.md#metal)與[輸出幀率](architecture.md#時間)，核心與 `FlowMetal` 支援後開放給 SDK。演算法與模型優先放在 `flow-modules`，AI-04 要求不需安裝即可使用時才內建。原版 DRBA、GMFSS 含限學術用途的 softsplat，不採用；Apple 的 `VTLowLatencyFrameInterpolation` 只有 2、4 倍，無法均勻輸出 60 fps。
    - 網路來源的後續（PLAY-05 已勾選，見 [Network](../docs/architecture/modules.md#network)、[FFmpeg](../docs/architecture/modules.md#ffmpeg)；HLS 的其餘見 [FFmpeg](architecture.md#ffmpeg)，帳號見[平台整合](architecture.md#平台整合)，SMB 與 WebDAV 的實機驗證見[待實機驗證](#待實機驗證)）：
        - `PacketSource` 的 demux 快取（見[狀態機與 Seek](architecture.md#狀態機與-seek)）：目前前向只有 `HTTPSource` 的 16 MiB、`SMBSource` 的 3 個區塊與各軌的 packet ring，往回超出保留的範圍即重新請求。
        - ADTS `.aac` 的 seek 從已記錄的幀往後讀到目標（見 [FFmpeg](../docs/architecture/modules.md#ffmpeg)），網路來源上遠的目標要讀很久，改為依位元率估計位置、再往後讀校正。
    - Frame Graph 與使用者 shader 的後續（現況見 [Frame Graph](../docs/architecture/rendering.md#frame-graph)、[UserShaders](../docs/architecture/modules.md#usershaders)、[VapourSynth](../docs/architecture/modules.md#vapoursynth)）：
        - Metal 4 的 Frame Graph 節點（現況見 [Metal](../docs/architecture/modules.md#metal)）：時間窗與改幀率（見 [Metal](architecture.md#metal)），隨第一個需要前後幀的 GPU 節點（如 AI-02）做；出貨的節點上線時加 Metal 段的 playback 情境，與 `play-1080p24-h264-frame-node` 對照。
        - Frame Graph（見 [Frame Graph](architecture.md#frame-graph)）：參數變更沿用實例，待第一個不必重新求值即可換參數的節點類型；GPU 段的工作量上限，待第一個出貨的昂貴 Metal 節點（AI-02）實測；拖動預覽時 bypass 昂貴的段（見「核心介面與設計待辦」）。
        - 依刷新率的輸出幀率（見[時間](architecture.md#時間)），補幀（AI-04）時一起做。
        - VapourSynth：浮點輸出；預設節點 QTGMC（場序取自 `VideoFrame.fields`）；重腳本的 seek 成本待有 QTGMC 依賴的機器量測（見 [VapourSynth](architecture.md#vapoursynth)）。
        - 使用者 shader：`.metal` 的 `//!BUFFER`，配置規則待定（見 [GLSL 與使用者 Shader](architecture.md#glsl-與使用者-shader)）。
        - Deinterlace／IVTC 節點（VID-10）：前置已完成（場序與 soft telecine 見[核心協定](../docs/architecture/engine.md#核心協定)；VideoToolbox 不硬解交錯式 H.264，由 FFmpeg 軟解）。其後：
            - Soft telecine 改為影片時間：現依場的格線（`timeGrid`，59.94 Hz）以 3:2 顯示；改為輸出均勻的 24000/1001 PTS、去掉 `timeGrid` 後，在 24／120 Hz 上每幀等長。需 `FlowModuleAPI` 的共用時間軸（`FlowFFmpeg`、`FlowVideoToolbox` 共用）與混合內容（如廣告為 29.97i）時重新錨定；開檔時的偵測已有（見[核心協定](../docs/architecture/engine.md#核心協定)），Matroska（索引只有關鍵幀）與 HLS 尚未偵測。
            - HEVC 以場為畫面（`field_seq_flag`）時每場解成一張半高的畫面，待節點配對成幀；沒有樣本，未驗證。
    - AI-01～03、VID-07：Frame Graph 已就緒，可開始；AI-01 的即時超解析已有 ArtCNN 模組（見「官方模組」），是否另做 Core ML 的較大模型待決定；Governor（AI-03）依各段與 Display 節點的計時決定品質層級。
3. **合成成本優化**（不用 AVPlayer、`AVSampleBufferDisplayLayer`，原因與數據見 [Presenter](architecture.md#presenter)；量測見[合成](../docs/benchmark.md#合成)）：`MetalLayerPresenter` 的畫面每幀由 `WindowServer` 以 GPU 合成（M4 Max、1280×720 pt：1080p24 約 1.75%、4K HDR10 60p 約 4.5%），QuickTime Player 則由顯示硬體直接疊合、幾乎為 0。逐項以探針 A/B，`WindowServer` GPU、GPU 能耗與 DRAM 頻寬下降，且 pass 數、pacing 與畫質不退步才採用；不擋「逐步擴展」。
    - **探針**：`Compositing` 已有 `--engine`、`--fullscreen`；另加 `CAMetalLayer` 的 drawable 格式、寫入方式與尺寸變體，並以 IOReport 免 root 讀 GPU 能耗（`Energy Model`）與 GPU 的 DRAM 頻寬（`PMP`／`DCS BW` 的 `AGX`；顯示、解碼等硬體的頻寬需 root）。
    - **全螢幕**：控制列、OSD 出現時是否仍直接疊合（全螢幕的結果見[合成](../docs/benchmark.md#合成)）。
    - **無損壓縮 drawable**：最後一個 pass 改以 render pass 寫 `framebufferOnly` drawable，保留無損壓縮（compute 寫入使其失去，見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)），量 `WindowServer` 的讀取與 GPU；須與 ADR 17（只用 compute，見[架構決策](../docs/architecture.md#架構決策)）的 GPU context 記憶體一併權衡。
    - **`CALayer.contents` 放 Y'CbCr IOSurface**：以探針確認能否直接疊合（含 HDR）；可行時評估由 Display Graph 寫入它，取代 drawable。
    - **縮小合成範圍**：layer 只涵蓋影片區域，黑邊交給背景，減少 pass 寫入與合成的像素；視窗大於來源解析度時，比較以來源解析度輸出、由合成端縮放。
    - **視窗結構**：FlowMac 的 SwiftUI 視窗（`AppKitWindowHostingView`）、標題列與疊加層對合成的額外成本；直接疊合研究中它使影片無法直接疊合。
    - **無名稱色彩空間的 SDR 標記**：BT.470M（含 γ2.2）與 DCI-P3（白點不同）現依近似表標為 SMPTE C、Display P3（見[輸出色彩](../docs/architecture/rendering.md#輸出色彩)），FormatMatrix 的 `bt470m` 紅色 ΔE 11.3、`dci-p3` 100% 灰 ΔE 12.4（標為 `approximated`）。可改以這些 primaries、白點與曲線建的 `CGColorSpace` 精確標記 layer，由 ColorSync 轉換；探針確認 `WindowServer` GPU 不增加、直接疊合不受影響才採用。
    - **Graph tone mapping 的 drawable**：headroom > 1 時為 `rgba16Float` 的 extended linear Display P3（每像素 8 bytes，drawable 4～5 個，16 吋 MacBook Pro 全螢幕約 309 MB）。改為 `rgb10a2Unorm` + PQ、`toneMapMode` 為 `never`（compositor 照原值顯示，見[輸出色彩](../docs/architecture/rendering.md#輸出色彩)），drawable 記憶體、寫入與 `WindowServer` 讀取減半。須與[亮度基準](architecture.md#內建步驟)的實機校準一起做，並量 `WindowServer` GPU，確認不走 10-bit 的慢路徑。

---

## 已知問題

### 正確性

- **恢復 vsync 後的第一個 drawable 回報 `presentedTime` 0**：display link 暫停後恢復（如暫停時 seek）的第一個 drawable 照常上屏（螢幕擷取確認），presented handler 卻回報 0，`Present`、`framesPresented` 與延遲估計都漏掉它；同新 layer 的頭兩個 drawable（見[執行緒與元件](../docs/architecture/rendering.md#執行緒與元件)）。處理方式待查（如恢復時先 present 一個重繪的幀，或不依 handler 計數）。
- **Graph tone mapping 全螢幕掉幀**：`render.tonemap=bt2390` 在 120 Hz 內建螢幕全螢幕播 `bench-2160p60-hevc10-hdr10.mp4` 穩定掉 1/3 幀（約 40 fps），GPU 時間 278 µs、late 0，程式中看不出原因；視窗模式不掉（可能在外接 60 Hz 螢幕上）。重現：開 `mcp.enabled` 並開該檔，經 MCP `set` `render.tonemap` 為 `"bt2390"`、`window.fullscreen` 為 `true`，等 4 s 後相隔 10 s 讀兩次 `statistics`，比較 `framesRendered`、`framesDropped`、`framesPresented`、`display.framesSubmitted`、`display.framesSkipped` 的每秒差值與 `display.maxInFlight`、`presentationLatency`；對照組為內建螢幕的視窗模式與全螢幕的 `render.tonemap=system`。假設：display link 每秒只回呼約 40 次（`framesRendered` 約 40/s、`display.framesSkipped` 不增）；沒有 drawable 或 slot，約 20 次 `render` 回傳 `deferred`（`display.framesSkipped` 約 20/s）；`WindowServer` 合成全螢幕的 `rgba16Float` layer 超過一個 refresh，丟棄或合併 drawable（`display.framesSubmitted` 約 60/s、`framesPresented` 約 40/s）。與[合成成本優化](#下一步建議順序)的 Graph tone mapping drawable 一起查。
- **多聲道降混的方式**：libswresample 輸出 Float32 時不正規化降混矩陣，超過滿刻度的部分由核心限制峰值（見[音訊圖](../docs/architecture/audio.md#音訊圖)）。各編碼一致的降混方式仍待訂定（PLAY-14）：可設 `rematrix_maxval` 為 1（響度低 7.7 dB），或由解碼器降混（AC-3 每個 packet 配置 13 → 4、指令 −31%，但響度低 7.4 dB 且係數依碼流，解碼器須隨輸出聲道數重開）。超過 1.0 的樣本在輸出裝置是否確實削波未實測（部分 HAL 路徑先以浮點套用軟體音量再轉為整數）。
- **ID3v2 tag 在 4 KiB 到 1 MiB 之間的 MP3、ADTS `.aac` 無法開啟**：`FFmpegDemuxerFactory.probe` 只讀 4 KiB，libavformat 跳不過 tag 時分數上限為 24，低於門檻（如附封面的 MP3，以 64 KiB tag 實測）。可在 tag 超出時改讀到 tag 之後再探測。
- **MPEG-TS 開檔漏掉的時鐘跳動**：開檔取樣漏掉的跳動（見 [FFmpeg](../docs/architecture/modules.md#ffmpeg)）不計入 `Track.duration`，讀到之前 seek 到其後的段，落點差該跳動的量；二分的位置用完後不再取樣（大檔案約只能找出 4 個跳動）。取樣上限與多節目皆無樣本，未以真實廣播錄影驗證；可改為契約允許開檔後更新時長，或背景完整掃描。
- **倍速切換的音畫過渡**：音畫差約 `|Δ速率| ×（輸出延遲 + 到下一次 IO callback 的等待 + time-stretch 的過渡）`。低於 `hardResyncThreshold`（50 ms）時時鐘以至多 0.5% 的速率修正，差距持續數秒；超過時一次跳過整個誤差（藍牙達數百 ms、多幀），加速時畫面停住、減速時跳幀。由程式推得、未實測；改法見[時鐘與 A/V 同步](architecture.md#時鐘與-av-同步)的倍速的時鐘過渡。
- **起播後首段音訊前暫停，時鐘停得略早**：起播後到第一段音訊播出前，時鐘最多早一個輸出延遲（藍牙約 200 ms）；回報的位置已不早於起點，但這時暫停，時鐘停在起點前。改法見[時鐘與 A/V 同步](architecture.md#時鐘與-av-同步)的倍速的時鐘過渡。
- **平行測試下仍會 flaky 的測試**：全部 package 同時跑 `scripts/test.sh` 時偶發、單獨跑通過，各見一次：`SubtitleTests.libassDrawsTheCues`、`HTTPSourceTests.backlogSuspendsTheRequest`（暫停的 task 被取走一個 chunk、仍高於低水位時 `state` 不是 `.suspended`），及一次重負載下 `PlayerSessionTests` 五個 audio fallback 測試同時失敗（其中兩個以 1 s clip 等 `.playing` 的已改為 3 s，未確認即為原因；其等待失敗時已附 state、位置、audio decoder 與 events）。先找根因、不放寬斷言（已查的 flaky 測試中多個實為產品的 race 或 bug）。
- **Metal shader validation 延後擷取待回報 Apple**：`MTL_SHADER_VALIDATION=1` 時 `MTL4PipelineDataSetSerializer` 在同步編譯返回後 7～11 ms 才收到 pipeline，Metal 無 API 可等待，故 `serializeAsArchiveAndFlush` 可能寫不出 archive（`cachesBySource` 跑整個 UserShaders 測試 150 次有 13 次；不開 validation 100 次 0 次；單獨跑 150 次 0 次），`cachesBySource` 以 `withKnownIssue` 標記。validation 下 `makeArchive` 本就載入不了寫出的 archive，故不影響產品。已排除兩個假設：同時編譯相同原始碼（8 個並行擷取 × 20 輪皆有 archive）、擷取用的 compiler 提早釋放（`withExtendedLifetime` 仍 100 次 19 次缺）。以 Feedback Assistant 回報，附量測與重現步驟。
- **Metal shader validation 的 heap 問題待回報 Apple**：`MTL_SHADER_VALIDATION=1` 時重用的 `MTL4CommandBuffer` 保留已釋放 heap 的未 retain 參照，再次 commit 即存取已釋放的物件；Flow 以 pass memory 改變時換新的 command buffer 避開（見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)）。以 Feedback Assistant 回報，附約 40 行的重現程式（不在 repo 內，須重寫）。第三方節點的 residency set 若含 heap 會遇到相同問題（換 pipeline 而 pass memory 沿用時）；可先以 residency set 含 heap 的測試節點確認，再於 slot 的 `DisplayResources` 改變時也換新 command buffer。
- **Metal 非同步編譯的崩潰待回報 Apple**：經 LaunchServices 啟動時，`MTL4Compiler` 的 `completionHandler:` API 讀到已返回堆疊上的 hash key，在 `MTLHashKey::getHashTools` 崩潰；Flow 改用同步 API 避開（見 [DisplayRuntime](../docs/architecture/rendering.md#displayruntime) 的編譯執行緒）。以 Feedback Assistant 回報，附崩潰堆疊與 lldb 的觀察（該位址在已返回的 worker 堆疊，由 AGX 非同步建立 pipeline 的 dispatch 區塊建立）；最小的 `.app` 未能重現，觸發條件未明。第三方模組用該 API 會遇到相同問題。
- **VapourSynth 的求值無法中止**：載入時的求值在 `frameGraphFirstFrameTimeout`（10 s）內延後首幀；`makeSegment` 永不返回時，該呼叫持有的資源不釋放。libvsscript 的 `evaluateBuffer` 全程持有行程共用的 mutex，其他求值的 `setVariable` 與 `retire` 的 `freeScript` 都等它（VapourSynth 82 實測），故不返回的求值也擋住之後所有媒體的載入、Seek 重建與釋放，每段各用一個 queue 無效。根本解法為改回 XPC helper（見[主要風險](architecture.md#主要風險)）；未量的相容性與成本見 [VapourSynth](architecture.md#vapoursynth)。

### 效能與量測

- **`Metal4DisplayPipeline.render.sampled` 的配置次數會浮動**：同一個 build 的 p0 為 4 或 6（`e812c35` 與 `d819c18` 各跑 6 次，分布相同），門檻為 0 故 `micro` 時常誤報；找出偶爾多出的 2 次，或改 gate p50。
- **PERF-02 的餘裕**：`warm` 的 `firstFrame` p90 約 286 ms（預算 300，M4 Max），與 ScreenCaptureKit 量到的上屏時間相差約 10 ms。p50 分段：dyld 到 `Activate` 約 76 ms；模組啟用到影片 view 進入視窗約 120 ms，多為 AppKit 與 SwiftUI（主選單約 20 ms、建立視窗約 20 ms）；`History` 約 14 ms，查詢本身約 1 ms，其餘是 main actor 在做視窗的第一次 CA commit，預先開啟 store 無效；`Load` 到第一次 `Render` 約 20 ms，其中 VideoToolbox 建 HEVC session 與 `AVAudioEngine` 的 output 並行、各約 7～8 ms，只縮短其一無效（HEVC warm-up 加上不等音訊輸出再 bind）；`Render` 到上屏約 25 ms。不在首幀路徑上：bind 前調整視窗（第一次 `Render` 等的是 vsync）、延後建立控制列（在首幀上屏之後）、Effects 縮放器的準備（此情境不發生）。
- **`279996b` 之後的退步（未完成，續查）**：`cff31fa` 的 `open-2160p60-hevc-hdr10` 已以 `fc04cf3`（worker 在量測前啟動 VideoToolbox，`5144175` 起）與 `799baf7`（offscreen presenter 的首幀如 `MetalLayerPresenter`，`ecc420f` 起）修正，同機 A/B 的 `open` 54.7／54.7 ms、`firstFrame` 101.6／102.0 ms（`279996b` 對修正後）。對 History 其餘的增量來自本機：新行程第一次呼叫 Core Audio HAL 約 50 ms（幾乎都在等 `coreaudiod`，其中兩次 `tccd` 查詢各 12～15 ms），`279996b` 本身現在 `open` 54～58 ms（History 33.8 ms），重記 baseline 即吸收。剩下：
    - 指令（同機 A/B，`279996b` → `cff31fa`，三輪皆同）：`MockFrameSegment.next` 1516 → 1550、`FrameReorder.receive` 2726 → 2761、`RenderLoop.catchUp` 1497 → 1516、`SyntheticDecoder.decode.direct` 857 → 867、`DisplayProgram.uniforms` 240.1 → 246.2、`DisplayGraph.compile` 9911 → 9983。已知的 overhead：`FrameFields.progressive` 是跨 module 的 `static let`，`VideoFrame.init` 的預設參數、`PictureParser.picture`、`VTVideoDecoder.decode`、`FrameSinkBridge.push` 等每次都呼叫它的 addressor 並為此保存暫存器（`FrameReorderProbe.announce` 由 22 增為 39 條）；改為 `@inlinable` 的計算屬性（連同 `init`）後重量。`MockFrameSegment.next` 另有 `39bd60d` 的兩個 atomic，可把 epoch 改為 atomic、只在 `failsAtFrame` 時計數 pull、`MockRootSource` 的位置改為 atomic，省去每幀三次上鎖。`DisplayProgram.uniforms` 的函式本身逐條相同，差異在 benchmark 的 closure，未查明。
    - 只有時間的 Micro 退步不重現（同機交替 3 輪 × 5 行程，`279996b` 對 `cff31fa` 的 p50）：`DisplayEncoder.encode.overlay` −1.2%、`LibassRenderer.render.changed` −1.8%、`PresentationLog.recordPresented` −1.1%、`PictureOrder.parse.h264` 0%、`Metal4DisplayPipeline.render.node` −0.2%、`SurfaceTextureCache.overlay` −1.4%、`SyntheticDecoder.decode.direct` −1.0%、`FlowMetrics.increment` −0.3%。
    - 未查：`paused-2160p60-hevc-hdr10` 的 `interruptWakeupsPerSecondX100` 90 → 100；`play-1080p24-av1-sw` 的 `powerMilliwatts` +19.5%（`5144175` 起不載入 `FlowVideoToolbox`，與舊紀錄可能不可比）。
- **`ended-1080p24-h264` 偶有高 CPU**：偶有整段 p50 約 10%（重跑為 0.06%），未記錄是哪個指標；有預算的只有 `totalCPUPercentX100`（本行程加 `VTDecoderXPCService`）。假設依可能性：其他 client 的 `VTDecoderXPCService` 只因同名而計入（worker 啟動後出現的 instance 都算，如閒置時的媒體分析）；Flow 自己的 instance 在 drain 後做背景工作；Flow 行程的非引擎執行緒。引擎執行緒的 CPU 以 0 gate，可排除。第一個假設的機制由程式碼確認：worker 一啟動就記下既有的 instance 並排除，之後其他 client 新起的 instance 照樣計入 `totalCPUPercentX100`。螢幕鎖定時連跑 20 次（100 個 worker）未重現：每個 worker 恰一個 instance、在 worker 啟動後 19～35 ms 建立（模組啟用時的 warm-up），`totalCPUPercentX100` 最高 0.11%；同時有 Brave 的 instance 全程存在，已被排除。改以啟動時間落在 worker 啟動到量測結束之間判斷，與現行規則等價，分不出其他 client。下次出現時看 `environment.vtDecoderInstances` 與 `environment.vtDecoder*StartMilliseconds`：多於一個 instance 或啟動時間不在 warm-up 附近，即為其他 client；再以私有 API `responsibility_get_pid_responsible_for_pid` 只計入與 worker 同一 responsible 行程的 instance（實測其他 instance 對到 Brave；命令列工具的 instance 對到啟動它的終端機 App，而非工具本身）。`reselect-1080p24-h264` 停用 VideoToolbox 期間 Flow 的 instance 不結束（各次改選同一 pid）；依 responsible 行程判斷也涵蓋 instance 結束後重啟。
- **視窗被遮住時仍全速解碼**：遮住時 Flow 不用 GPU、只依時鐘消耗到期的幀，`VTDecoderXPCService` 照常解碼（4K60 HDR 約 82M 指令／秒）。`kVTDecodeFrame_DoNotOutputFrame` 仍要解碼參考幀、只省輸出與轉換，且使幀佇列變空，無助益。與 `VideoDecoder.skip`（見[核心協定](architecture.md#核心協定)）一起做：顯示停住時略過非參考幀，重新可見不需 Seek。以 `powermetrics` 或電池放電量到 media engine 差距達數百 mW 時再處理。
- **`ended` 時解碼 session 仍保留**：EOF 後 binding 保留（最後一幀留在畫面、可再 seek），4K HEVC 10-bit 的 session 使 `VTDecoderXPCService` 多約 144 MB。只釋放 VT session 省不多：`SurfaceTextureCache` 仍持有 pool 的 IOSurface（unload 時才清空），扣掉畫面上的一幀最多約 120 MB。設計：停在 `ended` 一段時間後由核心停下影像解碼、丟棄 decoder，快取只留目前一幀；`seek`／`play` 時經 `replaceDecoder` 重建，不改契約。以 unload 與 `ended` 的 footprint 相比會高估：unload 另清快取，服務行程也可能結束。屬效能優化，暫緩。
- **縮放器的 GPU 成本**：ShaderBench（M4 Max，median，含前置 pass）1080p→4K 的 Lanczos 458 µs、EWA Lanczos 1000 µs，4K→1080p 的 Lanczos 574 µs、EWA Lanczos 1506 µs；同尺寸的 `display.nv12` 為 43、23 µs。舊數字（1.70／1.36／2.9 ms）與「EWA 較快」已不成立。拋棄式實驗以 `ab.py` 交替比較，量測時另有程式佔用 GPU 約 30%，取多輪最低：
    - **依 tap 數特化無效**：kernel 只留單一 tap 數（放大的 `interpolate<3>`、`radial<7>`，4K→1080p 的 `convolve<7>`、`radial<13>`），Lanczos 與 EWA 都在 ±2% 內，輸出差 ≤ 1 code；各縮放器 pipeline 的 `maxTotalThreadsPerThreadgroup` 都是 1024，threadgroup 不因 fallback 變小。
    - **硬體 bilinear 合併有效**：放大改為 36 個 point read 慢 43%（與 fetch 數 36／25 成正比），4K→1080p 改為 144 個慢 114%；只把落在 texel 中心的 16 個改為 point read 也慢 9～13%。改為 point read 的輸出差 1～6 code（PSNR 63～69 dB），來自 bilinear 合併的 fetch：只改 texel 中心者輸出不變。
    - **瓶頸**：GPU counter 無法由 `xctrace` 取得（只錄到 RT Unit Active），改以拆解估計。卷積換成單次 fetch（只剩前置 pass 與最後的 pass）時放大 128 µs、縮小 300 µs；保留權重、拿掉 fetch 時放大 −45%、縮小 −19%；保留 fetch、權重改為常數時不變。放大受 fetch 數限制，權重運算（約 130 µs）藏在 fetch 之下；縮小約一半是 4K 的前置 pass，其餘的權重運算與 fetch 各約 200～300 µs 且重疊。
    - **數據支持可分離的 pass，不支持特化**：水平 pass 在前、垂直留在最後的 sampler。放大每個輸出像素的 fetch 由 25 降為約 7.5，預估 458 → 300～350 µs；4K→1080p 由 36 降為約 18，但權重運算變為 1.5 倍而成為瓶頸、前置 pass 不變，不另以查表計算權重時預估不會變快。代價：多一個 pass（縮放器的 Golden plan 由 2 個 pass 變 3 個）、4K 輸出時 3840×1080 或 1920×2160 的 `rgba16Float` 中間 texture 約 33 MB（寫、讀各一次，heap 峰值 +33 MB）；核心須支援縮放器自帶的水平 pass。EWA 不可分離，不受益。屬效能優化，暫緩；實作時以 `ab.py` 確認輸出差 ≤ 1 code。
- **只重繪 overlay 的 GPU 時間高於整幀**：4K 輸出、3 個 pass 加字幕時，App 內只執行 `redrawPasses` 的幀 GPU 時間 p50 231 µs，高於整幀的 158 µs。原因在 GPU 時脈或快取狀態（未分離），不在 redraw 本身，不需修改。ShaderBench（M4 Max，median）：連續送出時 `redraw.sharpen+overlay.2160p` 139 µs、`redraw.scale.lanczos+sharpen+overlay.1080p-up-2160p` 138 µs，整幀為 459、808 µs；以 `--gap-ms` 8／42／250 稀疏送出時所有案例都慢 2～3.7 倍，redraw 為 290～410 µs、整幀為 990～1130、2945～2965 µs，最便宜的 4K 單 pass `display.overlay-pq.2160p` 也從 122 升到 320～390 µs。同一時脈下 redraw 一律較便宜；暫停或只有字幕變化時 redraw 是唯一的 GPU 工作，GPU 停在低時脈（或快取已冷），比播放中的整幀慢。可選：螢幕解鎖時以 `sudo powermetrics --samplers gpu_power -i 100` 比較靜態與動態 ASS 字幕時的 GPU 頻率確認。

### 待實機驗證

- **Passthrough 未經實機**：`FlowCoreAudio` 的獨佔與還原只以假的 HAL 測試，並在內建喇叭上確認 hog mode 的取得與釋放、IOProc 的啟停；開發機沒有列出 non-mixable 格式的裝置，故設定視窗不列出 `audio.passthrough`，只能在 `settings.json` 開啟（見「下一步」的 PLAY-16）。`FlowAVAudio` 只在取樣率或聲道數改變時回報格式變更，換到同格式的 HDMI 裝置要到下次載入或切換 `audio.passthrough`、`playback.rate` 才改為直通。驗證步驟：
    1. 以 HDMI 接上能顯示輸入編碼的擴大機或電視，在「系統設定 › 聲音」選為輸出；「音訊 MIDI 設定」中該裝置的格式選單須列出 AC-3（encoded digital）等格式，否則換接收端。
    2. `scripts/make-fixtures.sh` 產生 `Benchmarks/Corpus/Generated/` 的 `ac3-51.mp4`、`eac3-51.mkv`、`dts-51.mkv`、`truehd-51.mkv`；`settings.json` 設 `"audio.passthrough": true` 後啟動 Flow，以 `log stream --predicate 'subsystem == "Flow"' --info` 看 `passthrough:` 與 `FlowCoreAudio` 的 `claimed device` 訊息。
    3. 逐一播放：接收端顯示 Dolby Digital、Dolby Digital Plus、DTS、Dolby TrueHD 且中置有正弦音；不支援的格式應回到 PCM 照常出聲。記下各格式選到的 physical format（`'cac3'` 或 `'lpcm'`）。
    4. 暫停、seek、改 `playback.rate`（回到 PCM 再回直通）、切換 `audio.mute`（靜音）後皆正常；`audio.volume` 不影響音量。
    5. 還原：暫停後與結束 Flow 後，「音訊 MIDI 設定」的格式回到原本的 PCM，其他 App 可出聲；播放中拔掉 HDMI 或改選內建喇叭，Flow 改以 PCM 從喇叭出聲。另以 `kill -9` 結束播放中的 Flow，記錄裝置是否仍停在 AC-3 格式（獨佔應由系統釋放）。
    6. 通過後依「下一步」的 PLAY-16 收尾，結果寫入 [Passthrough](architecture.md#passthrough)。
- **Graph tone mapping 未在實機校準**：compositor 與 Graph 兩條路徑的亮度未以 ScreenCaptureKit HDR 擷取校準（見[內建步驟](architecture.md#內建步驟)的亮度基準），只以 offscreen 輸出對參考值驗證；非 EDR 外接螢幕與亮度調整時 `contentsHeadroom` 的跟隨亦未目視確認。
- **SMB 與 WebDAV 只在本機的容器驗證**：單元測試以 libsmb2 的 server 與 loopback HTTP server 執行；另以 Docker 在本機對 Samba 4.23（`smbd`，guest 與帳號密碼）與 Apache 2.4 的 `mod_dav`（Basic、Digest）經引擎播放、seek，帳號錯誤與檔案不存在的錯誤也確認過。未在區網的 NAS 或 Windows、Wi-Fi 與 VPN 上驗證。步驟：
    1. 在 NAS（Synology、QNAP 等）與 Windows 的共用資料夾放 `bench-2160p60-hevc10-hdr10.mp4` 與 `bench-1080p24-h264.ts`，以 `flow 'smb://user:pass@<主機>/<共用>/<檔案>'` 播放：開檔、seek、播完，統計 OSD 無因 I/O 的丟幀；以有線與 Wi-Fi 各一次，並試 `<主機>.local`、IP 與 `DOMAIN;user`。
    2. 要求簽章與要求加密（Windows 的 `Set-SmbServerConfiguration -EncryptData $true`、Samba 的 `server smb encrypt = required`）的共用資料夾可播放；只開 Kerberos 的網域會失敗（未含 Kerberos），記下訊息。
    3. 暫停 20 分鐘以上再播放、播放中拔網路線或關 Wi-Fi 數秒再接回：應自動重新連線、從原處接著播；一直斷線時，逾時與重試用完後提示錯誤，期間介面不卡住，停止播放立即返回。
    4. WebDAV：對 NAS 的 WebDAV、Nextcloud（`davs://…/remote.php/dav/files/<user>/…`）以 `davs` 與帳號密碼播放與 seek；自簽憑證的伺服器應以系統的 TLS 錯誤失敗。
    5. 結果與差異（含 NetBIOS 名稱等無法解析的主機）寫入 [Network](../docs/architecture/modules.md#network)，修正後移除本項。
- **發行 CI 未驗證**：v0.1.0 的 DMG 與 `flow-module-0.1.0.zip` 已 notarize，Cask 與 formula 以 Homebrew 安裝通過，`module-sdk.yml` 以 deploy key 同步成功；`release.yml` 的憑證匯入、建置、發布與以 deploy key 寫入 tap 的 `tap` job、`website` job 尚未在 CI 跑過（見「下一步」的發行 CI）。

### 功能成本

依[抽象化稅](../docs/benchmark.md#抽象化稅)記錄並 review，不受 50 KB 限制。全域已做的縮減（資料平面以外 `-Osize`、橋接 C 的模組 `-disable-reflection-metadata`）見[最佳化等級](../docs/architecture/packages.md#最佳化等級)。`executable.dylibCount` 為原始值，gate 只比 `executable.extraDylibCount`（見 [Binary size](../docs/benchmark.md#binary-size)）；標「AppKit 已載入」者以 `DYLD_PRINT_LIBRARIES` 對照最小的 AppKit 程式（macOS 27.2），不增加啟動工作。

| 功能 | 增量 | 已做的縮減 | 可再縮減 |
| --- | --- | --- | --- |
| 設定（CFG-01～04、UI-05；分頁化 UI-07、UI-12） | `totalBytes` +151 KB、分頁化 +143 KB；多為 FlowUI 與 FlowController | 拿掉 `Set`、多數 `Dictionary` 特化與泛型 `Data` 寫入（−16 KB） | 設定視窗的列由 `PropertyDescriptor` 產生；「影像」分頁與控制面板共用縮放區段；快捷鍵改為列內編輯 |
| 字幕（SUB-01／02） | `totalBytes` +73 KB（FlowEngine +53 KB） | 拿掉未用的 `Hashable`（−10 KB）；元件選擇改為 `ComponentSelector` 的單一迴圈（FlowEngine −17 KB；`totalBytes` −33 KB 含其他元件） | — |
| libass（`FlowLibass`） | `totalBytes` +1.82 MB；`executable.dylibCount` 48 → 52（FriBidi；libc++、libhvf、libiconv 為 AppKit 已載入） | HarfBuzz、FreeType 以 `-Os` 並拿掉用不到的功能，symbol 1.58 → 0.91 MB | 其餘 `HB_LEAN` 項目（改變可變字型、直書或錨點的排版）；`HB_MINI`（只有 `morx` 的字型排錯） |
| 容器（PLAY-04：matroska、ogg、wav、mp3、flac） | FFmpeg +168 KB | — | 不開 ogg 與 Vorbis |
| 軟解（PLAY-04） | `libavcodec.framework` +3.1 MB；FlowFFmpeg symbol 91.6 → 129 KB | — | 拿掉 VideoToolbox 已涵蓋的 HEVC（只剩硬解失敗時的 fallback 與無 RExt 硬解的晶片）或 H.264（只為 High 10／4:2:2／4:4:4） |
| Annex B 容器（PLAY-04：mpegts、avi、flv） | `libavformat.framework` +186 KB；FlowFFmpeg symbol +39 KB | — | — |
| ADTS `.aac`（PLAY-04） | FlowFFmpeg symbol +5.3 KB；`totalBytes` +16 KB（`__TEXT` 多一頁） | — | — |
| RGB 排列（PLAY-04：`gbrp`、`gbrp10`、identity matrix） | `totalBytes` +0.8 KB；symbol +3.0 KB（FlowModuleAPI +2.1 KB） | — | — |
| 12／16-bit 與低位對齊的單色排列（PLAY-04） | `totalBytes` +16 B；symbol +3.2 KB（FlowModuleAPI +1.9 KB） | — | — |
| LATM AAC（PLAY-04：`aac_latm` 解碼器與 parser） | `libavcodec.framework` +16 KB；FlowFFmpeg symbol +2.1 KB | — | — |
| 縮圖（PLAY-06） | `totalBytes` +108 KB | 快取改用陣列、元件選擇改為迴圈、含 existential 的 struct 改為 class（−17 KB） | 拿掉設定視窗的開關（約 4 KB） |
| 環繞音訊解碼（PLAY-16 fallback） | `libavcodec.framework` +354 KB（DTS 約 300 KB） | — | AC-3、E-AC-3 改由 `FlowAudioToolbox` 交給系統（見[技術選型](architecture.md#技術選型)） |
| Passthrough 輸出（PLAY-16：`FlowCoreAudio`） | `totalBytes` +34 KB；FlowCoreAudio symbol 39.8 KB；`executable.dylibCount` 不變（CoreAudio 已由 `FlowAVAudio` 載入） | `-disable-reflection-metadata`（−16 KB） | — |
| AV1（`FlowDav1d`） | `totalBytes` +712 KB | `-Os` 與 `trim_dsp`（−82 KB） | 只開 8-bit（約減半，沒有 AV1 硬解的晶片無法播放 10-bit AV1） |
| AV1 硬解（`FlowVideoToolbox`） | FlowVideoToolbox symbol +0.6 KB；`totalBytes` 不變 | — | — |
| Now Playing、「關於」、播放紀錄（PLAT-02、PLAT-04、LIB-01） | `totalBytes` +177 KB；`executable.dylibCount` 52 → 55（MediaPlayer；SwiftData、`libswiftObservation` 為 AppKit 已載入） | 覆寫的 `Codable` 改為 property list（−20 KB） | — |
| HTTP(S) 來源（PLAY-05：`FlowNetwork`） | `totalBytes` +53 KB；FlowNetwork symbol 40.5 KB；`executable.dylibCount` 不變（CFNetwork 已由 Foundation 載入）；每個播放中的來源至多預讀 16 MiB | — | — |
| 開啟網址（PLAY-05：`OpenURLView`、⇧⌘O、拖放連結） | `totalBytes` +22 KB（FlowUI symbol +19 KB、FlowMac +4 KB） | — | — |
| SMB 與 WebDAV 來源（PLAY-05：libsmb2、`SMBSource`、`WebDAVSourceFactory`） | `totalBytes` +318 KB（`smb2.framework` 281 KB、主執行檔 +36 KB）；FlowNetwork symbol 40.7 → 83.7 KB；`executable.dylibCount` 59 → 60、`executable.extraDylibCount` 7 → 8（`smb2.framework` 隨啟動載入，只依賴 libSystem；warm 載入約 0.3 ms：`dlopen` p50 0.30 ms、連結它的空程式啟動多 0.28～0.36 ms（M4 Max），約 PERF-02 預算的 0.1%，故暫不延遲載入）；每個播放中的 SMB 來源 5 MiB 的區塊 | libsmb2 以 `-Os`、`-dead_strip` 建置；不含 Kerberos，啟動不另載 GSS、Kerberos framework | 第一次開 `smb` 網址時才 `dlopen` libsmb2（啟動不載入；須以 `dlsym` 取用到的 19 個函式，且 SwiftPM 的 binary target 一律連結，須另行嵌入）；libsmb2 只匯出 Flow 用到的符號（server API 只供測試的 `LoopbackSMBServer`，須另尋測試用的 server） |
| HLS（PLAY-05：hls、webvtt demuxer，`MediaOpenerIO`） | `libavformat.framework` +67.6 KB（含 hls 選入的 ac3、eac3 demuxer）；FlowFFmpeg symbol +16.1 KB；連同下列，`totalBytes` 另 +35.6 KB（主執行檔 `__TEXT`、`__DATA` 各多一頁） | — | 不開 webvtt（有字幕 rendition 的 multivariant playlist 便開不了） |
| 能否 seek（`playback.seekable`、`MediaOpener.cancel()`） | FlowEngine symbol +4.6 KB（含 HLS 的 `cannotOpen`）、FlowUI +1.2 KB、`FlowPlayerAPI` 的翻譯 +1.7 KB | — | — |
| Frame Graph 與使用者 shader | `totalBytes` 約 +4.2 MB（SPIRV-Cross 1.59 MB、glslang 1.50 MB）；`executable.dylibCount` 55 → 56（libc++，AppKit 已載入） | CryptoKit 改用 CommonCrypto | 不用 GLSL 前端時延遲載入（改為 dynamic framework）；SPIRV-Cross 只留 MSL 後端 |
| 使用者 shader 的 `//!BUFFER`、storage 紋理與 `.metal` 的 `//!TEXTURE` | `totalBytes` +16.6 KB（`__TEXT` 多一頁）；FlowUserShaders symbol 290.5 → 311.6 KB；內建 pass 不變（ShaderBench median `sharpen+overlay.2160p` 460.8 µs、`scale.lanczos+sharpen.1080p-up-2160p` 760.0 µs，M4 Max），不用 storage 的 shader 編碼不變；kernel 用到 storage 的 pass 在 dispatch 前等同一幀之前的所有 pass（一個 barrier，失去與它們的並行），未量 | — | 節點向 runtime 宣告自己讀寫的 storage，只等讀寫同一 storage 的 pass |
| Community Modules（MOD-04：`ModuleCatalog`、`CommunityCatalog`、「模組」頁面的區段） | `totalBytes` +79 KB（主執行檔 `__TEXT` +66 KB、翻譯 +13 KB）；symbol FlowUI +26.1 KB、FlowExternal +20.5 KB、FlowPlayerAPI +10.2 KB、FlowModuleFormat +9.2 KB；`executable.dylibCount` 不變 | 模組與前端共用 `CatalogModule`、`ModuleUpdate`，manifest 與清單共用 JSON 讀取，manifest 比對只在 `flow-module`（−16 KB） | — |
| 第三方模組（MOD-01） | symbol：FlowExternal 125 KB、FlowModuleFormat 59 KB，`totalBytes` 增量未單獨量測；`Security.framework`（AppKit 已載入） | `FlowExternal` 以 `-disable-reflection-metadata`（symbol −10 KB）；`FlowModuleFormat` 以 `-Osize` 只少 2.6 KB、主執行檔不變且違反 link 順序，未採用 | 控制平面另成 `-Osize` 的 target（見[分層](architecture.md#分層)） |
| Frame Graph 的預讀（0.5 s、至多 256 MiB）、換用解碼器的條件與幀率改變 | `totalBytes` +16 KB（`__TEXT` 多一頁）；FlowEngine symbol +8.9 KB；`executable.dylibCount` 不變。轉送輸入的段（VideoToolbox 的 surface 屬 `VTDecoderXPCService`）：1080p24 預讀 5 → 12 幀，解碼 surface 13 → 20 個（40.8 → 62.7 MB）；4K60 HDR10 預讀 5 → 10 幀，13 → 18 個（323.6 → 448.1 MB）；本行程 footprint 不變（±2 MB） | — | 調低 `EngineConfiguration.frameGraphPrereadSeconds`、`frameGraphPrereadBytes` |
| Metal 4 的 Frame Graph 段（`Metal4FrameSegment`、`Metal4FilterNode`） | `totalBytes` +16 KB（`__TEXT` 多一頁）；FlowMetal symbol +25 KB（段 15 KB、測試用的 `InvertFilterNode` 3.2 KB）；`executable.dylibCount` 不變 | 輸出平面與輸入共用 `SurfaceTextureCache<SourceTextures>` 的特化（−3.7 KB） | `InvertFilterNode`、`InvertNode` 移到只供測試與 Benchmarks 的 target |
| VapourSynth 的 GBR 輸出、腳本編輯與 plugin 清單 | `totalBytes` +80.7 KB（主執行檔 +66.7 KB、翻譯 +14 KB）；FlowVapourSynth symbol 267 → 326 KB，多為兩個設定頁面的 SwiftUI view；`executable.dylibCount` 不變；列出 plugin 時才載入 VapourSynth | — | — |
| 場序與 soft telecine（VID-10 的前置：`FieldOrder`、`FrameFields`、`timeGrid` 與偵測，VideoToolbox 的 SEI 與 ProRes 幀標頭） | `totalBytes` +16.6 KB（`__TEXT` 多一頁）；symbol FlowFFmpeg +6.9 KB（偵測約 5 KB）、FlowMedia +3.9 KB、FlowEngine +1.8 KB、FlowVideoToolbox +0.7 KB；`executable.dylibCount` 不變；可能 soft telecine 的串流在 MPEG-TS 開檔時多讀至多 8 幀。每幀指令（`VideoFrame` 多 2 bytes，stride 仍 56）：`FrameReorder.receive` +1.3%（約 35 條，超過 Thresholds/ 的 1%）、`SyntheticDecoder.decode.direct` +1.2%、`FrameSelector.select` +1.2%、`MockFrameSegment.next` +1.1%（最新量測見[效能與量測](#效能與量測)）、`RenderLoop.catchUp` +0.9%；`DisplayProgram.uniforms` +2.4%（約 6 條，加入 `timeGrid` 後出現，該函式不讀任何改動的型別，原因未查明）；`PictureOrder.parse.h264` −1.2% | — | — |
| `display-resample`（`video.sync` 預設，`PCMResampler`；`1e5b755`） | 每幀指令（Audio render 執行緒的重取樣）：`play-1080p24-h264` +15.4%（1.202M → 1.388M）、`play-1080p24-h264-ac3` +11.4%、`play-2160p60-hevc-hdr10` +7.8%，總指令 +7.4%；同一 build 以 `video.sync` = `audio` 播放時與 `279996b` 相差 0.2%（1.235M 對 1.233M），故 baseline `279996b` 之後 Minimal 的增量全來自它；pass 數、拷貝與配置次數不變。縮減後（`9e7e3db`）對 `279996b`：+11.6%、+8.6%、+6.3%（縮減前同機同法 +14.5%、+10.6%、+7.6%） | 只在鎖定時重取樣；SIMD 濾波、任何 frame 數都不配置（見[重取樣](../docs/architecture/audio.md#重取樣)）；雙聲道以 `ld2` 取樣並展開聲道迴圈，每 1024 個音訊幀 89.8K → 68.5K 條，輸出逐位元相同 | 剩下的多為 32 tap 本身（每幀約 44 條）。不可行：省去相位間內插（16384 個相位、2 MB 的表仍只 19 kHz 84.0 dB，低於現況 86.8 dB）；減少 tap（20 kHz 平坦而 28 kHz 的鏡像壓 80 dB 約需 30 tap）。未試：先以 half-band 升兩倍再以短濾波器內插 |

---

## 核心介面與設計待辦

- 未實作的介面：`VideoFrame.dynamicHDR`、`VideoDecoder.skip`（[核心協定](architecture.md#核心協定)）；Minimal 刻意省略，對應功能前補回。
- `AudioFormat` 另缺 `bits_per_coded_sample` 與 bit rate（ADPCM IMA WAV、WMA 等的解碼需要）；PLAY-04 啟用這些編碼時補上。
- `PlayerStatistics` 提供各啟動階段時間戳（行程內讀不到 signpost）。
- 不依時鐘的播放模式（presenter 驅動的虛擬 `HostClock`），供 throughput benchmark。
- **拖動預覽**：拖動 seek 時 bypass 昂貴的 Frame Graph 段；設計待定：何謂昂貴（如段的每幀耗時超過幀長）、核心如何得知正在拖動（連續的 `.keyframe` seek，或另設 Property）、放開後的 `.exact` seek 是否等段重建。
- **能力恢復時保留字幕軌**：見[字幕](architecture.md#字幕)的軌道意圖；第三方模組的 Display 階段或模組改選需要時做。
- **單檔覆寫**：`sub.delay`、`sub.track` 不可保存，故無法單檔記住（mpv 會），須在 `PropertyDescriptor` 區分「可寫在設定檔」與「可單檔覆寫」；MCP 的 `load` 可加 `start` 參數以續播；關閉續播的設定（mpv `resume-playback=no`）、清除紀錄的介面與紀錄上限隨 LIB-02 媒體庫設計。
