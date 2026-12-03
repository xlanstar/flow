# Flow Benchmark：未實作

> 尚未實作的 Benchmark 設計。章節標題與 [`docs/benchmark.md`](../docs/benchmark.md) 一致；完成時把段落搬過去，改寫成現況。

## 結構指標

### Zero-copy

- **穩態**：必要的 CPU 存取與拷貝（軟解寫入 pool、VapourSynth 邊界）由 plan 登記為跨 runtime 邊界成本，數量須完全相等。

## 量測

### CPU

- **跨行程成本**：以 `powermetrics` 取得整機能耗與 `WindowServer` 的 CPU（需 sudo）；`WindowServer` 的 GPU 已免 root 讀取（見[合成](../docs/benchmark.md#合成)）。

### Binary size

- **量測對象**：納入 `scripts/sign.sh` 產生的 DMG。
- **FFmpeg**：configure 啟用的元件清單做 snapshot。

## 情境與語料

- **情境**：PERF-03（8K HEVC／AV1）、4K VP9 10-bit。
- **語料來源**：解碼成本依內容而異，情境改以下載的真實影片為主（見[語料](../docs/benchmark.md#情境與語料)）；邊界案例（VFR、超長 GOP）以 ffmpeg 生成。
- **覆蓋**：
    - 8K HEVC：PERF-03
    - 4K AV1：dav1d、PERF-03
    - 4K VP9 10-bit：VideoToolbox VP9 硬解
    - VFR、超長 GOP：邊界案例

## 基礎設施

- **`OffscreenPresenter`**：gate 的 Playback 情境加螢幕顯示模式，量測 `CAMetalLayer` drawable 與合成成本（螢幕上只有 `launch`（只比預算）、`compete` 與合成探針量測）。

## 抽象化稅

- 已註冊但停用的模組，熱路徑指標等於 Minimal。
- 抽象化稅預算套用到 Minimal 以外的情境。
- **外部模組**：解碼器經 C ABI 與直接註冊的比較見[抽象化稅](../docs/benchmark.md#抽象化稅)；另量 frame runtime 每幀的 continuation；`launch` 另加已安裝 N 個測試模組的情境（見[外部模組](architecture.md#外部模組)）。

## Shader

- **逐 pass 計時**：以 `MTL4CounterHeap` 在每個 pass 前後寫 timestamp（`Metrics` trait 才編譯），直接量節點成本，不靠案例相減。
- **Gate**：經 `scripts/bench.sh shader` 在 gate 機器對 baseline 比較，並做環境檢查（`Environment.setUp()`、`check()`）。
