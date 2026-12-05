# 音訊

> 音訊輸出的實作。時鐘與同步見 [`engine.md`](engine.md#時鐘與-av-同步)，格式見 [`codecs.md`](../codecs.md#音訊)。

`FlowAVAudio` 以 `AVAudioEngineOutputFactory` 註冊 `AudioOutput`，由 AVAudioEngine 實作；passthrough 的 burst 由 `FlowCoreAudio` 的 `ExclusiveOutputFactory` 以 Core Audio HAL 輸出（見 [Passthrough](#passthrough)）。

## 音訊圖

- **節點**：任何速度都是 `AVAudioSourceNode`（interleaved Float32）直接接輸出，不經 mixer；音量與[響度正規化](#響度正規化)由核心的 `AudioRenderSource` 套用，倍速見[倍速](#倍速)。
- **格式**：取樣率跟隨裝置，由解碼器重取樣到輸出格式（非即時執行緒）；核心的 `PCMResampler` 只在 `display-resample` 時於 Audio render 執行緒微調速度（見[重取樣](#重取樣)）。最多雙聲道，由解碼器降混。
- **滿刻度**：降混不正規化係數（中置與環繞 −3 dB，與立體聲音軌同響度），5.1 可達滿刻度的 2.4 倍，有損編碼也會略超過。核心的 `AudioPCMSink` 在 Audio decode 執行緒寫入 PCM ring 前限制峰值：一次寫入會超過滿刻度時增益在 1 ms 內降到 1／峰值（最低 −12 dB，涵蓋 7.1 的 3.1 倍；損壞 packet 的更大峰值交給削波），途中與超出的樣本削到 ±1，之後以 12 dB/s 回到 1；增益為 1 且未超過時只掃描峰值、樣本不變。每個世代從 1 開始；passthrough 不經過。
- **格式變更**：裝置的取樣率或聲道數改變時，output 以 `AudioRenderSource.outputFormatDidChange()` 通知核心，通知前後仍以舊格式輸出、由 output unit 轉換。核心在 `Flow.AudioControl` 停止輸出、以 `AudioOutput.updateFormat()` 取得新格式，輸出保持停止到 renderer 換上新格式的 PCM ring，再重建音訊解碼器，並從播放位置重新解碼（同[解碼策略](engine.md#解碼策略)）；連續的通知依序處理，格式已換上時不再重建。`AVAudioSourceNode` 會從建立時的格式轉換，故換格式時重建。

## Render

- render block 不捕捉任何值，經 `AudioRenderSlots` 找到 `AudioRenderState`，Swift 不在 render 執行緒做參照計數。
- `AudioRenderState` 由兩部分組成：`OutputTimeline`（`FlowModuleAPI`，供各 `AudioOutput` 共用）為每次拉取標上 sample time 與聽到的時間，並依輸出的不連續與丟棄的樣本跳動；`TimeStretchState` 為 time-stretch 的狀態機，決定直接拉取或經 time-stretch（見[倍速](#倍速)）。
- 只呼叫 `AudioRenderSource` 與 time-stretch 的 audio unit、讀 atomic 與運算：無鎖、無配置、無 log 與 signpost（硬即時，見[執行緒分級](engine.md#執行緒分級)）。
- 限制只在 render callback 內；Core Audio 每個 IO 週期在 callback 外自行上鎖一次，屬正常。
- 需要量測 callback 時，只把時間戳寫入 ring buffer，signpost 由其他執行緒發出。

## 倍速

速率與音量同為資料路徑的參數：`setRate`、`flush` 只寫 atomic，render 執行緒在下一個 buffer 套用，不停止引擎、不改圖（AirPods Pro 上重啟一次 stop 加 start 約 290–440 ms，且丟掉已拉出的樣本、使時鐘倒退）。

- **Time-stretch**：`AUNewTimePitch`（保持音高）不在圖中，由 render block 直接 render（`TimeStretcher`）；reset、設速率與 render 都在 render 執行緒，不與 render 並行。它只收 planar 樣本。
- **正常速度**：不經 time-stretch，無額外延遲與成本。
- **進入**：reset 後以速率 1 預捲一個延遲（4096 frames）並丟棄輸出；速率 1 的 unit 是逐位元相同的純延遲，之後的輸出即從下一個樣本接續。
- **離開**：回到速率 1 再 render 一個延遲後，unit 待輸出的正是最後送入的 frames；改從歷史播放它們，再直接拉取。進出都不丟、不重複樣本。
- **時間戳**：sample time 為已拉取的 frame 數，進出不跳動，時鐘不重新錨定；輸出不連續（重啟、overload、`flush` 丟棄 time-stretch 內的音訊）時才跳。延遲回報該次拉取的首個 frame 何時被聽到：預捲依輸出位置，倍速另加 unit 延遲 `a + b / rate`（建立時以速率 1、2 的回報值校正）。

## 重取樣

`display-resample` 鎖定時（見[同步模式](engine.md#時鐘與-av-同步)），核心的 `PCMResampler` 在 Audio render 執行緒微調音訊速度。它屬同步邏輯，與音量相同在核心，任何 `AudioOutput` 都適用、不改介面；格式轉換仍由解碼器負責。

- **濾波器**：polyphase windowed sinc，Kaiser β 8、32 taps、256 個相位間線性內插，截止於 Nyquist 的 0.95；係數表所有 renderer 共用。比例在 1 ± 1.36% 內（1.2% 的影片速度、0.05% 的時鐘微調與 0.1% 的漂移修正），超出即 fault、改為直接拉取。
- **音質**：1 kHz 正弦的訊噪比 93 dB；48 kHz 時 20 kHz 約 −0.1 dB；44.1 kHz 時平坦到約 18 kHz、20 kHz 約 −2.2 dB。只在鎖定時。
- **成本**：1024 frames 雙聲道約 68K 條指令；以 512 frames 為一段處理，任何 frame 數都不配置；雙聲道另有展開的迴圈，輸出與其他聲道數的逐位元相同。
- **連續**：未鎖定而有 cadence 時直接通過、保留歷史；進入時預讀 17 frames 一次，輸出從下一個樣本接續；離開時以至多 0.1% 把相位移到整數 frame，播完預讀的樣本再直接拉取，不丟、不重複樣本。新世代、往前逐幀後恢復播放與換輸出時清空。
- **時間**：聽到的媒體時間取濾波器的分數位置，依各段 PCM 的起點換算，跨音訊缺口也正確；濾波器延遲因此不計入輸出延遲。

## 響度正規化

Property `audio.normalize`（預設關、可保存）把節目響度調到 −18 LUFS；屬核心，與音量相同，任何 `AudioOutput` 都適用。

- **依據**：即時量測，不讀 metadata：MP4／MOV 的影片幾乎不帶 ReplayGain／R128 標籤。`LoudnessMeter` 依 ITU-R BS.1770-4（EBU R128 採用的量法）計算 integrated loudness：K-weighting（依取樣率設計，48 kHz 時即標準的係數）、400 ms block 每 100 ms 一個、−70 LUFS 絕對閘與 −10 LU 相對閘；每個聲道權重 1（最多雙聲道）。目標同 ReplayGain 2.0；EBU R128 的 −23 LUFS 是廣播的節目響度，對一般影片偏小聲。
- **增益**：`−18 − integrated` dB，最多 +12 dB；放大時另限制在已量到的最大取樣峰值到 −1 dBFS 的餘裕內，但不因峰值低於 0 dB。只調整整體響度、不壓縮動態：峰值已近滿刻度的電影幾乎不放大。
- **量測**：在 Audio decode 執行緒，核心的 `AudioPCMSink` 量測實際寫入 PCM ring 的樣本（[限制峰值](#音訊圖)之後，放大的餘裕即對播出的樣本成立）；block 累計在預先配置的直方圖（`LoudnessHistory`，0.1 LU 一格），不配置；每完成一個 block 以 `PlaybackAtomics.loudnessGainBits` 發布線性增益。自載入起累計、跨 seek；換輸出格式時新的 sink 沿用同一份 `LoudnessHistory`。關閉時不量測，再開啟時沿用已量到的結果。
- **套用**：Audio render 執行緒只讀 atomic 與運算：輸出為樣本 × `audio.volume` × 響度增益（靜音為 0，關閉時增益為 1）。增益下降同音量在一個 buffer 內漸變，上升最快 3 dB/s，避免由少量音訊得出的估計讓聲音忽然變大；每個世代的音訊開始時（起播、seek 後）與往前逐幀後恢復播放時前面是靜音，直接採用目前增益。解碼領先播放 `audioLowWater`～`audioHighWater`（0.25～0.5 秒），更大的峰值在播出前就已降低增益。
- **倍速**：量測在 time-stretch 之前、以媒體時間計，不受 `playback.rate` 影響。
- **成本**：關閉時 Audio decode 每次寫入、Audio render 每個 buffer 各多讀一個 atomic；開啟時 Audio decode 每個樣本兩個 `Double` biquad 與平方和（雙聲道以兩個 SIMD lane 同時計算），Audio render 增益上升時每個 buffer 一次 `exp`。

## Passthrough

Property `audio.passthrough`（預設關、可保存）開啟、`playback.rate` 為 1，且有音訊輸出的裝置接受該軌的 burst 時，AC-3、E-AC-3、DTS、TrueHD 不解碼，以 IEC 61937 封裝原樣送到擴大機或電視（PLAY-16）。`FlowAVAudio` 只輸出 PCM，`supportsPassthrough` 為 false；burst 由 `FlowCoreAudio` 獨佔裝置輸出。

- **承載**：沿用 PCM ring 與 `AudioRenderSource`，不另設位元組的 ring。`PCMFormat.passthrough` 標示樣本為 burst：每個 16-bit word 是一個 Float32 樣本（`word / 32768`，可逐位元還原），格式為 IEC 61937 的承載（如 E-AC-3 為四倍取樣率）。封裝由 decoder factory 負責（`passthroughFormat(for:)`、`make` 收到該格式），如 [FFmpeg](modules.md#ffmpeg) 的 spdif muxer。
- **不改動樣本**：renderer 不套用音量與響度正規化，音量交給擴大機；音量為 0 或靜音時送出靜音（burst 之間本就是 0）。`AudioPCMSink` 不量測響度，輸出不做 time-stretch。
- **選擇**：`AudioChain` 以第一個回報 burst 格式的 decoder factory 為準，依序 `make` 接受該格式的輸出（`AudioOutputFactory.supportsPassthrough`），輸出須採用該格式，再以回報同一格式的 factory 建立封裝器；任一步失敗即改為解碼成 PCM，給第一個開得了的輸出。
- **切換**：`audio.passthrough` 或 `playback.rate` 使是否允許直通改變，或輸出回報格式變更（裝置不再或開始接受 burst）時，在 `PipelineCommandQueue` 換輸出：停住舊輸出，建立新的輸出、PCM ring 與解碼器或封裝器，從播放位置以 `.exact` 重新解碼（同[格式變更](#音訊圖)）；暫停時保持暫停。封裝器失敗時該軌之後只解碼。換好之前，直通中的輸出不理會 `setRate`。
- **同步**：burst 不能重取樣，直通時不使用 `display-resample`，以 `audio` 同步（見[同步模式](engine.md#時鐘與-av-同步)）。
- **輸出**：AVAudioEngine 只輸出可混音的 PCM，burst 改經 Core Audio HAL 獨佔裝置（同 mpv 的 `coreaudio_exclusive`）。`FlowCoreAudio` 的 `ExclusiveOutputFactory` 只接受 burst，PCM 交給 `FlowAVAudio`：模組排在它之後，解碼的音訊先由它開啟。系統預設輸出裝置有該 burst 的格式、且沒有其他行程獨佔時，`supportsPassthrough` 為 true。
- **格式**：在裝置各 output stream 的 `kAudioStreamPropertyAvailablePhysicalFormats` 中，找取樣率與聲道數相同的 16-bit native-endian 格式，`kAudioFormat60958AC3` 優先於 non-mixable 的整數 PCM；可混音的格式不採用，HAL 可能改動其樣本。
- **獨佔**：`start` 依序以 `kAudioDevicePropertyHogMode` 獨佔預設輸出裝置、可設時關閉混音（`kAudioDevicePropertySupportsMixing`）、把 stream 的 physical format 設為選定的格式並等裝置換好，再啟動 `AudioDeviceIOProc`。IOProc 經不保活的指標找到 `ExclusiveRenderState`，以 2048 frames 為一段拉取，把樣本 × 32768 寫回 16-bit word，其他 stream 寫靜音；限制同 [Render](#render)。延遲同 `FlowAVAudio` 計入裝置、stream、safety offset 與 IO 緩衝。
- **還原**：只還原自己改過的，依原格式、混音、獨佔的順序逐項嘗試，失敗只記 log：`stop`（含暫停）、`start` 中途失敗與輸出釋放時都還原。`ExclusiveClaims` 記錄行程內各輸出獨佔的裝置，一個裝置只給一個輸出；模組停用時（含結束 App 的最後一步）停止全部並還原。本行程先前未還原的獨佔，下次 `start` 接手並在停止時釋放。
- **裝置變更**：播放中監看預設輸出裝置、裝置的存活與獨佔、stream 的 physical format，不再如 `start` 所設時以 `outputFormatDidChange()` 通知核心，核心依上方「切換」換回 PCM，或在仍接受 burst 的新裝置重新 `start`；自己的變更不通知。停止期間換了裝置時，`start` 發現不接受即通知並失敗。
- **時間**：時鐘照常依輸出的 sample time（`OutputTimeline`）；burst 的長度等於它所含音訊的長度（AC-3 每 1536 frames）。起播與 seek 時修剪到目標時間、往前逐幀後恢復播放時修剪到續播點（見[逐幀](engine.md#逐幀)），第一個 burst 可能不完整，接收端略過沒有前導碼的資料；接收端的解碼延遲無法查詢，不補償。

## 裝置與延遲

- **IO 緩衝**：1024 frames（預設的兩倍），IO 週期與其固定成本減半；多出的 10 ms 由延遲補償，只有暫停與音量變慢。依裝置範圍夾限，每次啟動重新套用。
- **延遲**：裝置、串流、safety offset、IO 緩衝，啟動與裝置變更時重新查詢；倍速時 render 執行緒另加 time-stretch 延遲（見[倍速](#倍速)）。
- **裝置變更**：引擎自行停止後在新裝置上重啟；格式不同時見[格式變更](#音訊圖)。停止期間換的裝置在 `start` 時檢查。

## 生命週期

- **執行緒**：`start`、`stop`、`updateFormat` 在核心的 `Flow.AudioControl` 呼叫，可阻塞於裝置（見[執行緒模型](engine.md#執行緒模型)）；它們持 `control` 鎖。`setRate`、`flush` 寫入各 render state 共用的 `AudioRenderParameters`（換格式後沿用），`format` 讀快照，都不經此鎖、不等它們。
- **暫停**：`engine.stop()`，釋放 IO 資源。不用 `pause()`：恢復後 host time 從暫停處繼續，落後暫停的時長。
- **預熱**：模組啟用時背景建立一次 output unit，先付載入 audio HAL 與 plug-in 的成本（M4 Max 約 65 ms），不開裝置 IO（PERF-02）。
