# Flow 官網設計與規格

> 範圍：`website/`，部署到 `https://flow.lanstar.dev`。

## 1. 目標

- 首頁：介紹 Flow、提供下載。
- 文件頁：內容就是 `docs/*.md`，Sidebar 另外設計，內部技術與規格文件放在最下方的 `Reference` 區塊。
- Benchmark 頁：以 `Benchmarks/History/*.jsonl` 畫出各機器的歷史趨勢；與 IINA、mpv、VLC、QuickTime Player 的比較在文件 `docs/compete.md`（§7.7）。
- 模組頁：列出 `community/modules.json` 的 Community Modules，並發布 Flow 讀取的 `/modules.json`（§6.6）。
- 對 AI 友善：每頁都有 Markdown 版本（`.md` 後綴或 `Accept: text/markdown`），並提供 `llms.txt` 與 `llms-full.txt`。
- 全站靜態輸出，部署到 Cloudflare Workers Static Assets，只用一個小型 Worker 處理 Markdown 協商。
- 不做 i18n，只有繁體中文。

不做的事：部落格、分析追蹤、伺服器端執行（SSR runtime）。

## 2. 技術選型

Bun（版本記在 `.tool-versions`）、TanStack Start、TanStack Router、fumadocs-mdx、fumadocs-core、valibot、Tailwind CSS v4、coss ui（Base UI）、TanStack Charts、Shiki、oxlint、oxfmt、Playwright、Wrangler；版本見 `package.json`。

- TanStack Redact 在建置時替換 React runtime，首次載入的 JS（gzip）少約 25%～47%。
- fumadocs 只用 `fumadocs-core` 與 `fumadocs-mdx`，畫面全部用 coss ui，維持單一設計系統。
- 送到瀏覽器的依賴只接受 MIT、Apache-2.0、BSD、ISC、OFL 授權；只在建置時使用的工具（Tailwind 的 Lightning CSS 等）列於 `THIRD_PARTY_NOTICES.md`。

## 3. 輸出

全站 prerender 到 `dist/client`。所有輸出檔都帶副檔名（如 `api/search.json`），靜態檔的 Content-Type 才會正確。

## 4. 內容來源

### 4.1 載入

- `source.config.ts` 以 `defineDocs({ dir: '../docs' })` 載入 `docs/*.md`。只用 `.md`，不用 MDX 解析，避免 `<`、`{` 造成解析錯誤。
- 開啟 `postprocess.includeProcessedMarkdown: { headingIds: false }`，供 `.md` 路由與 `llms-full.txt` 使用；不加 `headingIds: false` 時標題會帶 `[#id]` 後綴。
- 處理後的 Markdown 取自原始文字而非 mdast，§4.3、§4.4 的移除與改寫要另外以 `replaceSource()`（`fumadocs-core/mdx-plugins/stringifier`）套用。
- Vite `server.fs.allow` 加入 repo 根目錄，dev 時 `docs/` 的變更要能 HMR。
- 不在 `docs/` 放 `meta.json` 或任何網站專用檔案。

### 4.2 Slug

檔名與目錄一律 kebab-case，slug 即檔名：`getting-started.md` → `/docs/getting-started`。不符時建置失敗。`docs/` 目前是平的，之後出現子目錄時，路徑照樣保留。

### 4.3 Frontmatter 與標題

- 現有文件沒有 frontmatter。schema 用 valibot，欄位全部選填：`title`、`description`。
- `title` 沒填時取第一個 H1，並從內文移除這個 H1，避免頁面出現兩次標題。
- `description` 沒填時取緊接 H1 的引用區塊的純文字（例如 `> 範圍：macOS…`），用於頁首、`<meta>`、`llms.txt` 與搜尋結果。這個引用區塊只從 HTML 內文移除（頁首已顯示），Markdown 輸出保留。
- 找不到標題時建置失敗。

### 4.4 連結改寫（remark plugin）

| 原始連結                    | HTML                                                                        | Markdown 輸出 |
| --------------------------- | --------------------------------------------------------------------------- | ------------- |
| `requirements.md#perf-效能` | `/docs/requirements#perf-效能`                                              | 同左          |
| `../AGENTS.md#principles`   | `https://github.com/xlanstar/flow/blob/<ref>/AGENTS.md#principles`          | 同左          |
| `../brand/flow-mark.svg`    | `https://raw.githubusercontent.com/xlanstar/flow/<ref>/brand/flow-mark.svg` | 同左          |
| `https://…`                 | 不變，外部連結加 `rel="noopener"`                                           | 不變          |

- `<ref>`：版本號不是 `0.0.0` 時為 `v<version>`，否則為 `main`。網站隨 release 部署，連結和文件內容都指向同一版本。
- 圖片（`png`、`jpg`、`jpeg`、`gif`、`svg`、`webp`）改寫為 `raw.githubusercontent.com`，`blob` 網址無法當作圖片載入。
- 指向 `docs/` 中不存在的檔案或錨點、repo 外或不存在的檔案時建置失敗。

### 4.5 標題錨點

用 github-slugger，與 GitHub 渲染結果一致，`#perf-效能` 這類現有中文錨點不需修改。

### 4.6 Mermaid

- HTML：client 端渲染，圖表接近視窗（一個畫面內）才 lazy load mermaid，跟隨淺色、深色主題。渲染失敗時保留原始碼。
- `layout: "dagre"`：Mermaid 12 預設為 `elk`，而 `elkjs` 已以 stub 取代（§10.1）。
- Markdown 輸出：保留原本的 ` ```mermaid ` 區塊。

### 4.7 圖表

表格就是圖表的資料：在 GFM 表格正上方加一行註解，網站畫成圖表，GitHub 與 Markdown 輸出仍是表格。

```md
<!-- chart bar scale=row ref=Flow -->

| 指標     |    Flow |     mpv |
| -------- | ------: | ------: |
| CPU 能耗 |   15 mW |   97 mW |
| 記憶體   | 273 MiB | 881 MiB |
```

- 語法：`<!-- chart <type> [key=value…] -->`，值有空白時加引號，只寫 `key` 等於 `key=true`。
- 表格：第一欄是標籤，其他欄各是一個 series。儲存格為數字加單位（`1,215 MiB`），空白或 `—` 為缺值。
- 類型（`lib/chart/spec.ts`）：

    | type  | 選項                                                                                                                               | 呈現                                                  |
    | ----- | ---------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
    | `bar` | `scale=shared`（預設）或 `row`（每列各自的刻度）；`ref=<欄名>` 強調該欄；`sort=asc`／`desc` 每列依數值排序（預設依欄序，缺值在後） | 每列一組橫條，數值照寫；有 `ref` 時其他 series 附倍數 |

- 建置時驗證（`lib/remark/remark-chart.ts`）：未知的類型或選項、註解後不是表格、儲存格不是數字、同一刻度內單位不同、`ref` 不是欄名，都讓建置失敗。
- HTML：`<Chart>`（`components/mdx/chart/`）以 coss `Tabs` 切換圖表與表格，表格 `keepMounted`，沒有 JavaScript 時仍在 HTML 中。
- Markdown 輸出：移除註解，保留表格。其他 HTML 註解（例如產生區段的標記）在 HTML 與 Markdown 輸出都移除（`remark-docs.ts`）。
- 新增類型：在 `spec.ts` 加 valibot schema 與檢查，在 `components/mdx/chart/` 加 renderer 並登記；`.md` 語法不變。renderer 只拿解析後的資料，可用 HTML 或 TanStack Charts 畫。

## 5. Sidebar

### 5.1 定義

`src/lib/sidebar.ts` 是 Sidebar 的唯一來源，由它組出 fumadocs page tree，取代 loader 依目錄自動產生的樹。

- `title` 選填，用來縮短 Sidebar 顯示名稱，沒填時用頁面標題。
- `pages` 選填，列出巢狀在該頁之下的頁面；閱讀順序（上一頁與下一頁、`llms.txt`、總覽）為父頁在前、子頁依序在後。
- `Reference` 固定為最後一個區塊。
- 建置檢查：`docs/` 中每份文件都要出現在 Sidebar 恰好一次，Sidebar 中每個 slug 都要對應到檔案，否則建置失敗。新增文件時必須決定放在哪個區塊。
- `llms.txt` 的分節跟著同一份定義。

### 5.2 版面

- 最上方固定一個「總覽」連到 `/docs`，不屬於任何區塊。
- `Reference` 區塊以分隔線區隔，貼齊 Sidebar 底部。
- 有巢狀頁面的項目右側有展開鈕；目前頁面在其中時自動展開，子頁面縮排並以左側線條標示。

## 6. 頁面

### 6.1 首頁 `/`

靠左排版，不用光暈或漸層；各區塊以細線分隔，標題前標序號。輪廓表示規劃中、實心表示已實作，貫穿全頁。

- Hero：Flow、副標、按鈕與 brew 指令，下方是 `components/home/signal-path.tsx`：與 og.png 相同的 24 根音量條，幾何取自 `brand/flow-mark.json`。
    - 動態：一條水位線以 slit-scan 穿過音量條，第 i 根條顯示 (23 − i)/24 秒前的水位。前 20 根畫出水位線，連成過去一秒的波形；最後 4 根以墨色填到水位，成為水位計，水位以上與音量條同樣描輪廓、填極淡色，保留主圖形輪廓。下方兩端的 timecode 隨這一秒前進，中間以尺寸線標「24 幀 · 1 秒」，說明每根條是一幀。
    - 水位是數個頻率互不成倍數的正弦波的和，不會明顯循環；以 `requestAnimationFrame` 每幀計算並直接改寫 SVG path，時間連續，隨螢幕刷新率更新；不用影片，因為 24 fps 的影片看起來不流暢。
    - prerender 輸出 t = 0 的畫面，即 og.png 的構圖（實心主圖形、沒有水位線），沒有 JS 時也是這個畫面。動畫從同一幀接續：主圖形由最右根起依序洩水到水位，水位線由右往左逐根浮現，約 1.8 秒完成，載入時不跳動。只在視窗內執行，離開視窗或分頁隱藏時暫停，回來後從暫停處繼續。
    - 主圖形就是播放鍵（`docs/brand.md`），按下切換播放與暫停：暫停停在當下那一幀，虛線包絡改為實線，成為播放鍵的三角形；hover 或聚焦時包絡加深。按鈕在 `aria-hidden` 的 figure 之外，疊在主圖形上，hydrate 後才出現。`prefers-reduced-motion` 時預設暫停；按過之後記住選擇（`localStorage`）。暫停時不執行 `requestAnimationFrame`。
- 版本號在建置時從 `project.yml` 的 `MARKETING_VERSION` 讀出（與 `scripts/release.sh` 同一來源），下載連結指向該版本的 GitHub Release DMG。版本為 `0.0.0` 時不顯示下載按鈕，標示「尚未發行」，主要按鈕改為閱讀文件。
- 實測：取 `History/Compete/` 的最新紀錄（`m4-max`，不存在時取第一台機器）中最重的影片（`lib/benchmark/compete-hero.ts`）：每個指標顯示與 IINA（功能最接近）相比的倍數，以及各播放器由低到高的長條，QuickTime Player 標「參考」；指標同 `docs/compete.md`（`competeKeyMetrics`）；沒有紀錄時不顯示，完整結果連到 `/docs/compete`。
    - 動態：長條由左長出，依欄、再依列錯開；倍數不動，一進畫面就讀得到。
- 資料流：`components/home/pipeline.tsx` 依 `docs/architecture.md#資料流` 畫出 CPU、Media Engine、GPU 三條軌道，路徑由上往下各降一次、不回頭：Demuxer 在 CPU，VideoDecoder（VideoToolbox）在 Media Engine，`FrameReorder` 以後在 GPU；解完的幀沿路徑往右、順著第二段下降進 `FrameReorder`，與封包沿第一段下降一致（xl 以下改為縱向清單，各步驟標軌道，xl 起清單仍供螢幕閱讀器），規劃中的 Frame Graph 節點畫成輪廓；下方列出設計原則，前三項的編號對應圖上標記。
    - 模擬（xl 起）：以 `lib/pipeline-sim.ts` 模擬 1080p 23.976p H.264 在 M4 Max 120 Hz 內建螢幕的影片路徑，放慢 8 倍；佇列規則依 `docs/architecture/engine.md#批次喚醒` 與 `#時鐘與-av-同步`，`FrameQueue` 水位、`packetReadahead`、`packetLowWater` 與 GPU slot 數在建置時從 `EngineConfiguration.swift`、`FrameSubmitter.swift` 讀出（`lib/engine.ts`），讀不到時建置失敗；內容與耗時取自 M4 Max 實測，畫面上標明。
        - 內容依 benchmark 的 `bench-1080p24-h264.mp4`（x264、8 Mb/s、兩個 B 幀）：每 1.7～5 秒換場景，場景開頭與每 240 幀為 I 幀；幀大小平均 I 274 KB、P 57 KB、B 26 KB，隨場景與幀浮動，平均約 8 Mb/s；每 3 幀一個 P、前面兩個 B 幀，I 幀前一幀一定是 P，沒有 B 幀跨過 I 幀。
        - 耗時在 M4 Max 實測：VideoToolbox 以 `VTVideoDecoder` 的 session 設定、照引擎的批次解同一檔案，送出後約 1 ms 加每 65 MB/s 位元流輸出（P、B 約 2 ms、I 約 6 ms，批次第一幀喚醒解碼器多約 0.8 ms，30 秒內最慢 8 ms、沒有停頓），各幀在 VideoToolbox 內重疊、依解碼順序輸出；`VTDecompressionSessionDecodeFrame` 阻塞中位 0.65 ms。GPU 時間 95～190 µs 與呈現延遲 0 取自 Flow 在螢幕上播放時的統計（MCP `statistics`），每個 IOSurface 3,136,384 B 與 8 個 surface 同 `decodedSurfaceBytes`、`decodedSurfaces`。亂數以整數雜湊產生，prerender（JSC）與瀏覽器（V8）結果一致。
        - 順序依 `docs/architecture/engine.md#解碼策略` 的顯示順序：封包依解碼順序（I0 P3 B1 B2 P6 B4 B5）進出 `PacketQueue`，VideoToolbox 依解碼順序輸出；`FrameReorder` 在送出封包時依 `(epoch, POC)` 插入一格，解完的幀等在格內，最前一格已解完且屬較早 epoch、或等待的格數超過 reorder depth（2，取自 SPS）時推入 `FrameQueue`。等待中的幀不算 in flight，所以 Video decode 期間可再送封包，佇列會因此超過高水位，這正是 `FrameQueue` 除了高水位還要容下解碼器 `outputDelay` 的原因（`docs/architecture/engine.md#幀數預算`）；`FrameQueue` 只畫用得到的 16 格；`bun test` 鎖住封包依解碼順序、進 `FrameQueue` 的幀連號遞增、等待幀數不超過 depth 加一。
        - 封包與 surface 標幀號（末兩位）與類型：封包的幀號跳動，`FrameReorder`、`FrameQueue` 與「顯示中」連號，看得出在哪裡排序。`FrameReorder` 畫在 VideoDecoder 與 `FrameQueue` 之間的上方，下一個推出的在最右；還在解碼的幀留空格，後面的幀等在左邊。
        - IOSurface 從 `CVPixelBufferPool` 經 VideoToolbox、`FrameReorder`、`FrameQueue` 到「顯示中」，被下一幀取代後回到 pool 自己的位置，整趟不複製。surface 只在 VideoToolbox 開始解一幀時才從 pool 借出，與實際相同。交給 VideoToolbox 的封包從 `PacketQueue` 沿路徑走到 VideoDecoder 上方的解碼位置（三格，依解碼順序輪流，重疊的幀不疊在一起），等 pool 借出的空 surface 上來會合，縮進 surface，surface 由淡變實並接手幀號與類型；同一批的封包在畫面上錯開。畫面依模擬的事件序列重播（`components/home/choreography.ts`，純函式），每個 surface 依序走過每一站，不因模擬太快而略過：剛離開「顯示中」又立刻被借走的 surface 仍會先在 pool 自己的位置出現。移動一次一段直線，途中目標再變則先走完這一段；離開「顯示中」或新建時在原處淡出、在 pool 淡入，不橫越整張圖。落後超過一站時以兩倍速追上，`bun test` 鎖住每幀上屏時 surface 最多晚一段移動到達。減少動態效果下按播放時，surface 直接跳到模擬的位置，不畫封包。`PacketQueue` 與 `FrameQueue` 在水位之間成批補充；刻度尺的長刻度是 Render 執行緒的喚醒（5:5 pacing），GPU slot 在該幀完成前亮起；每幀上屏時 SIGNAL 點跳一下。
        - 下方兩張圖涵蓋畫面上最近 10 秒，時間由右往左：`FrameQueue` 深度（虛線為水位）與每幀的 VideoToolbox 耗時（I、P、B 幀由深到淺，滿格 8 ms，遠低於 1 幀的 41.7 ms）。旁邊是時間碼（每秒 24 幀，non-drop）、顯示中的幀（編號、類型、大小）、碼率、解碼與 GPU 耗時，以及 `PresentationLatencyEstimator` 的呈現延遲。
        - 再下方列出各執行緒的喚醒次數（醒著時圓點亮起）、顯示與丟幀數、經 CPU 的封包與留在 IOSurface 的像素位元組。
        - 模擬是純函式、可重現：prerender 輸出 1 秒時的狀態，hydrate 後從同一處接續，`bun test` 鎖住水位、slot 上限、每個 surface 恰在一處、丟幀為 0、每批喚醒一次、VideoToolbox 依解碼順序輸出，以及解碼耗時、GPU 時間、碼率與 surface 數符合實測。
        - 以 `requestAnimationFrame` 直接改寫 DOM，只在視窗內執行（xl 以下圖不顯示，也不執行）。暫停鈕在說明列；`prefers-reduced-motion` 時預設暫停，按過後記住選擇（`localStorage`）。
    - 動態：縱向清單的左側線條由上畫下，最後一個點落成 SIGNAL 點。規劃中的節點不動。
- 進度：建置時解析 `docs/requirements.md` 的勾選框，每個分類一列、每項需求一根長條，完成者為實心，標「— 待規劃」者為虛線外框（`components/home/progress.tsx`）。各列長條起點對齊以便比較，超出寬度時換行；sm 起名稱、計數、長條同列，以下名稱與計數在上、長條在下。長條連到該分類的錨點，hover 或聚焦時以 tooltip 顯示編號、狀態與內容；每個分類只占一個 Tab 停駐點，以方向鍵與 Home／End 在長條間移動。
    - 動態：完成的長條由輪廓填為實心，依列、再依長條錯開，約 1 秒。
- Hero 以下的動態（`components/home/reveal.ts`）：區塊捲進視窗時播放一次，以 CSS 動畫從起始狀態播到 prerender 的最終狀態。沒有 JS、hydrate 時已在視窗內或在視窗上方時不播放，畫面上看得到的東西不會消失；`prefers-reduced-motion` 時不播放。只動 `transform`、`opacity` 與顏色，不影響版面。

### 6.2 文件頁 `/docs/<slug>`

上一頁與下一頁依 Sidebar 順序；頁面動作有複製 Markdown、開啟 `.md`、在 GitHub 編輯。

### 6.3 文件總覽 `/docs`

由 Sidebar 定義產生，對應的 Markdown 是 `/docs/index.md`。

### 6.4 Markdown 元素

`components/mdx/` 把 Markdown 元素對應到 coss ui 元件。

### 6.5 共用

- 主題：預設跟隨系統，可切換並存在 `localStorage`；`<head>` 內嵌腳本在首次繪製前設定，避免閃爍。
- 配色依 `docs/brand.md`。favicon、apple-touch-icon、og.png 與 Logo 的圖形由 `scripts/generate-brand.py` 產生，不手改；og.png 的副標取自 `src/lib/site.ts` 的 `tagline`。
- 分享預覽：`lib/seo.ts` 為每頁輸出 Open Graph 與 X card（`summary_large_image`），`twitter:*` 與 `og:*` 的標題、描述、圖片相同，圖片皆為 og.png 並附尺寸與替代文字。

### 6.6 模組 `/modules`

`community/modules.json`（Community Modules，見 `docs/architecture/modules.md#community-modules`）的列表頁，頁首與頁尾的導覽為「模組」。

- 建置時以 `lib/modules/catalog.ts` 的 valibot schema 檢查（`strictObject`：不認得的 key 也拒絕，id 不分大小寫不重複），不符即建置失敗；`bun test` 另檢查同一個檔案。規則同 `FlowModuleFormat` 的 `ModuleCatalog`，改一邊時兩邊一起改。
- 每個模組一張卡片：名稱、說明、id、版本與 ABI、授權、SHA-256、repository 與 `.flowmodule` 的連結，依名稱排序；清單為空時顯示空狀態。頁首說明安裝方式，並連到 `/docs/module-sdk#community-modules` 與 GitHub 上的 `community/modules.json`。
- `/modules.json`：檢查後的清單（JSON 重新序列化），Flow 的「模組」頁面讀取；由 Static Assets 回應，以其 ETag 重新驗證。
- `/modules.md`：Markdown 表格（§8）。

## 7. Benchmark

方法與指標定義見 `docs/benchmark.md`；本頁只呈現結果，並連到 `/docs/benchmark` 與 `/docs/compete`。

### 7.1 資料來源

- `Benchmarks/History/<baseline>.jsonl`：每台機器（baseline，例如 `m4-max`）一個檔案，每行是一次 `scripts/bench.sh baseline` 的結果。格式由 `scripts/bench/summarize.jq` 產生。
- valibot 以 `looseObject` 驗證，容許 `bench.sh` 日後新增欄位；必要欄位缺少或型別不符時，以 `<檔案>:<行號>` 讓建置失敗。依 `date` 排序。
- `Benchmarks/History/Compete/<baseline>.jsonl`：每行是一次 `scripts/bench.sh compete --record`，格式同上，另有 `players: Record<string, string>`（以 test 前綴為 key 的版本，未安裝者省略）與 `display: string`（主螢幕）。test 為 `<player>-<clip>`。只用來產生 `docs/compete.md`（§7.7）。
- `Benchmarks/History/Launch/<baseline>.jsonl`：每行是一次 `scripts/bench.sh launch --record`，格式同上，另有 `display: string`（主螢幕）。只供重點指標（§7.3）。
- `Benchmarks/Thresholds/<target>.<test>.p90.json`：目前的 p90 門檻，有門檻的序列才畫 p90 與門檻。package-benchmark 內建 metric 的門檻名稱與 History 不同（`mallocCountTotal` 對 `Malloc(total)`），由 `lib/benchmark/thresholds.ts` 的對照表轉換；對不上的門檻在建置時發出警告。
- 網站只讀這些檔案，不改變其格式。
- `History/` 沒有檔案時，頁面顯示空狀態，建置不失敗。

### 7.2 建置產物

| 路徑                                  | 內容                                                  |
| ------------------------------------- | ----------------------------------------------------- |
| `/benchmark`                          | prerender 的 HTML：機器清單、預設機器的環境與重點指標 |
| `/benchmark/<baseline>/<target>.json` | 該機器、該 target 的欄式資料，選擇時才下載            |
| `/benchmark.md`                       | 各機器最新結果的 Markdown 表格（§8）                  |

欄式資料避免每次重複 key（目前每行約 47 KB）。

### 7.3 頁面 `/benchmark`

- 機器選擇預設為 gate 機器 `m4-max`，不存在時取第一個。
- 重點指標由 `lib/benchmark/highlights.ts` 定義，顯示最新 p50 與相對前一次的變化（§7.5）。target 為 `Launch` 者取 `History/Launch/`，其餘取 `History/`；沒有紀錄時顯示「—」。
- 趨勢圖（Micro、Size 展開後與 Playback 的卡片）：
    - X 軸為紀錄順序等距排列：紀錄時間不規則，用時間軸會擠在一起。從序列第一筆有值的紀錄開始畫，後來才加的 metric 不留空白。
    - 只畫 p50 與 p25–p75 區間帶，不提供百分位切換：p50 用於回歸，p90 只用於門檻（`docs/benchmark.md`）。有門檻時另畫 p90 與門檻。
    - 環境變更（macOS、Xcode、Swift、機型）畫成垂直虛線，避免把工具鏈造成的跳動誤讀為回歸。內容只在 tooltip 顯示，不畫在圖上：變更相近時文字會重疊。
    - dirty 紀錄畫成空心點。
    - 圖例只列出顯示中的圖表會畫的元素。
    - 只顯示最新一筆（篩選後）仍有的序列：改名或移除的情境留在 History，不上頁面。
    - 「不變的序列」需至少兩筆紀錄，新情境的唯一一筆不算不變。
- 需要注意（`lib/benchmark/flags.ts`）：p90 超過門檻，或最新一筆比前 5 筆都差、且偏離其中位數 1% 以上（§7.5 的雜訊範圍）。只比前一次會讓 Playback 的量測雜訊標出數十個序列。
- Micro 每個 test 只有少數 metric，以表格呈現：一列一個 test、一欄一個 metric，儲存格為最新 p50、相對前一次的變化與 sparkline，需要注意時在數值前加警示圖示，以 tooltip 說明原因；點一列展開該 test 的趨勢圖。sparkline 高度至少代表 5% 的相對範圍，避免雜訊看似劇烈跳動。
- Playback 每個 metric 一張卡片，依 test 分組，再依 `lib/benchmark/category.ts` 分類：
    - 最上方列出需要注意的序列，最嚴重者在前，連到對應卡片；分類收合時點擊會先展開。
    - 分類標出需要注意的數量，只預設展開第一個分類，以免頁面過長；卡片的數值前同樣有警示圖示與 tooltip。
    - 卡片進入視窗才渲染圖表，因為 Playback 有兩百多個序列。
- Size（`lib/benchmark/size.ts`）是確定性的，主要用於看 App 的組成：
    - 組成：`totalBytes` 依主執行檔、各 framework、資源、metallib 與其他檔案堆疊。
    - 最近變化：相對前一筆有任何 metric 改變的紀錄，以 Accordion 列出 commit（連到 GitHub）、總大小與變化項數；展開後依變化量列出模組、framework、資源、metallib 與 dylib 數。`executable.*` 的 segment 與 `linkMap.symbolBytes` 是它們的加總，不重複列出。
    - 每個分類一張表格，與 Playback 一樣以 TOC 導覽（xl 以上在左側，以下收合在表格上方）；模組符號再分為 Flow 模組、FFmpeg 與 C 函式庫、系統與 Swift runtime；可依大小、相對前次或相對最早排序，點一列展開趨勢圖。
    - 值只在 commit 間改變，趨勢圖與 sparkline 畫成階梯線，不畫區間帶。
- 篩選狀態存在 URL search params，網址可直接分享；預設值不寫進網址，也不新增歷史紀錄。
- 環境、重點指標在 prerender 時輸出；圖表在 client 端下載 §7.2 的 JSON 後渲染。

### 7.4 數值格式

`lib/benchmark/format.ts` 依 metric 名稱決定單位，以 `bun test` 測試。`formatValues` 讓一組值（表格的一列）共用最小值的單位。

### 7.5 方向

`lib/benchmark/direction.ts` 依 metric 名稱決定方向，以 `bun test` 測試。多數 metric 是成本，未列出的預設越低越好。

- 變好為綠色、變差為紅色；不分高低或相對變化小於 1% 時不上色，避免量測雜訊。前次為 0 時任何變化都上色，因為計數器須為 0。
- `/benchmark.md` 的表格加一欄方向。

### 7.6 本機查看

`/benchmark` 是唯一的趨勢圖。本機以 `bun --cwd website run dev` 開啟，讀工作目錄的 `History/`，可查看尚未 commit 的紀錄。正式網站呈現部署時 ref 上已 commit 的 History，`History/` 的更新要等下一次部署才會出現。

### 7.7 競品比較

與 IINA、mpv、VLC、QuickTime Player 的比較是 `docs/compete.md`，不是網站頁面：結果只有最新一次，以文件加圖表（§4.7）呈現即可，GitHub 上也讀得到。

- 標記 `<!-- compete:start -->`、`<!-- compete:end -->` 之間由 `bun run compete-doc`（`scripts/compete-doc.ts`）從 `History/Compete/` 產生，`scripts/bench.sh compete --record` 記錄後會執行；標記外的文字手寫。
- 每台機器：環境、播放器版本、螢幕、日期與 commit；每支影片一個 `<!-- chart bar scale=row ref=Flow -->` 表格，列為 `lib/benchmark/compete.ts` 的重點指標。同一列以 `formatValues` 統一單位（§7.4），表格只放 p50，倍數由圖表計算。
- `bun test` 檢查文件與 `History/Compete/` 一致。
- 舊網址 `/benchmark/compete`、`/benchmark/compete.md` 由 `public/_redirects` 301 到 `/docs/compete`、`/docs/compete.md`。

## 8. AI 友善

| 路徑                                                    | 內容                                                                                                                 | Content-Type                   |
| ------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------- | ------------------------------ |
| `/docs/<slug>.md`                                       | `# <title>`、`URL: https://flow.lanstar.dev/docs/<slug>`、處理後的 Markdown                                          | `text/markdown; charset=utf-8` |
| `/docs/index.md`                                        | 文件總覽                                                                                                             | 同上                           |
| `/benchmark.md`                                         | 每台機器：環境、最新一次各 target、test、metric 的 方向、p50、p90 與相對前一次的變化；附原始檔的 GitHub 連結         | 同上                           |
| `/modules.md`                                           | Community Modules 的表格：名稱與 id、說明、版本、ABI、授權、原始碼、下載與 SHA-256                                   | 同上                           |
| `/llms.txt`                                             | 依 [llmstxt.org](https://llmstxt.org) 格式：`# Flow`、摘要、依 Sidebar 分節的 `.md` 連結與描述，最後兩節為 Benchmark 與 Community Modules | `text/plain; charset=utf-8`    |
| `/llms-full.txt`                                        | 所有文件依 Sidebar 順序串接（不含 Benchmark）                                                                        | 同上                           |
| `/docs/<slug>`、`/benchmark`、`/modules` 加 `Accept: text/markdown` | 與對應的 `.md` 相同，加 `Vary: Accept`                                                                               | `text/markdown; charset=utf-8` |

- 「處理後的 Markdown」已套用 §4.3、§4.4：移除 H1、改寫連結。
- Accept 判斷用 `fumadocs-core/negotiation` 的 `isMarkdownPreferred`：只有 Markdown 的權重高於 HTML 才回傳 Markdown，瀏覽器的預設 Accept 一律拿到 HTML。

## 9. 搜尋

- `api/search.json` 在建置時產生，只索引文件，不含 Benchmark；第一次開啟搜尋時才下載。
- 搜尋視窗、combobox 與搜尋引擎不在入口 chunk（`components/docs/search-popup.tsx`），滑過或聚焦搜尋鈕時開始下載。
- 關掉 sort index：結果只依分數排序，可省下約 20% 的檔案大小。
- 用預設的 `multilingual` 斷詞，中文與英文詞（如 `IOSurface`）都搜得到。

## 10. 建置與部署

### 10.1 Vite

- `autoSubfolderIndex: false` 讓頁面輸出為 `docs/<slug>.html`、`404.html`；預設的 `<path>/index.html` 會讓 `auto-trailing-slash` 把 `/docs/<slug>` 307 到結尾 `/`，也不會產生 `404.html`。
- 自動探索會把 `benchmark/index.tsx` 另外輸出為 `/benchmark/`，以 `prerender.filter` 排除。
- `failOnError: true`：任一頁 prerender 失敗即建置失敗。
- prerender 只會沿頁面連結找頁面，`extraPages` 要補上：所有 `.md`、`/docs/index.md`、`/benchmark.md`、`/modules.md`、`/modules.json`、每個 `/benchmark/<baseline>/<target>.json`、`llms*.txt`、`api/search.json`、`sitemap.xml`、`robots.txt`、`404`。
- `redact()` 用預設 preset，不關任何功能（Dialog、Sheet 需要 portal）。
- `elkjs`（EPL-2.0 OR GPL-3.0-or-later）以 stub 取代。Mermaid 12 的預設 `layout` 是 `elk`，所以 `mermaid.initialize` 必須設 `layout: "dagre"`（§4.6）；用到 stub 時圖會渲染失敗，由 §10.6 的測試擋下；Mermaid 改用別的路徑匯入 elkjs 時 alias 會失效，由 `src/lib/elk-stub.test.ts` 擋下。
- `build` script 為 `bun --bun vite build`。`vite` 的 shebang 是 Node，不加 `--bun` 時 prerender 跑在 runner 的 Node 上（`start-static-server-functions` 需 Node ≥ 22.12）。

### 10.2 資料載入

靜態部署沒有伺服器，client 端換頁時呼叫一般 server function 會失敗。規則：

- route loader 呼叫的 server function 一律加上 `staticFunctionMiddleware`（`@tanstack/start-static-server-functions`，放在最後一個），在 prerender 時把結果存成靜態 JSON。
- 讀取檔案（`docs/`、`Benchmarks/`、`community/`、`project.yml`）只在 server function、server route 與 `vite.config.ts` 中進行。
- `History/` 與 `docs/` 的解析結果以 `lib/file-memo.ts` 快取到檔案修改為止：prerender 的每個 route 不重複解析，`vite dev` 仍看得到修改。
- 大型資料（Benchmark 序列、搜尋索引）不經 loader，改由 client 端 fetch 靜態檔。
- 文件頁不用 server function：loader 直接載入該頁編譯後的 chunk（`lib/doc-modules.ts`），標題與描述取自其 `frontmatter`，換頁只需一個請求。
- `lib/vite-docs.ts`：client 的文件 chunk 移除只供伺服器使用的 `_markdown`、`structuredData`（約一半大小）；prerender 為該頁的 chunk 輸出 `modulepreload`，hydration 不必等入口執行完才下載。

### 10.3 Cloudflare

`public/_headers`（由 `ASSETS` 套用，`worker.ts` 取檔的回應也有）：

- `/assets/*`：`Cache-Control: public, max-age=31536000, immutable`（檔名帶 hash）；其他維持預設的 `max-age=0, must-revalidate`。
- 全站：`Strict-Transport-Security`、`X-Content-Type-Options: nosniff`、`Referrer-Policy`、`Permissions-Policy`、`Content-Security-Policy`。CSP 的 `script-src` 要 `'unsafe-inline'`：TanStack Start 每頁內嵌不同的 hydration 資料，無法固定 hash；`style-src` 同理（mermaid 與元件的 inline style）。`img-src` 允許 `raw.githubusercontent.com`（§4.4 的圖片）。

`worker.ts` 的行為：

1. `*.md`、`/llms*.txt`：從 `ASSETS` 取檔，設定 §8 的 Content-Type。
2. `/docs`、`/docs/<slug>`、`/benchmark`、`/modules` 且 `isMarkdownPreferred`：改取對應的 `.md`，加上 `Vary: Accept`。
3. 其他：從 `ASSETS` 取檔，加上 `Vary: Accept` 與 `Link: <對應的 .md>; rel="alternate"; type="text/markdown"`。

其他路徑不經過 Worker，直接由 Static Assets 回應；`public/_redirects` 只對這些路徑生效（§7.7）。

### 10.4 CI

流程與 secrets 見 `.agents/skills/release/references/ci.md`。

- Check 的 `website` job 先建置再跑 prek：typecheck 需要建置產生的 `routeTree.gen.ts` 與 `.source/`。建置會跑 §4、§5、§7.1 的檢查，修改 `docs/` 或 `Benchmarks/History/` 時在 PR 擋下錯誤。
- 部署只寫在 `website.yml`，由 Release 以 tag 呼叫或手動觸發；只有最新版本的 release 會部署，backport 不會用舊版文件覆蓋網站。
- `concurrency: website-deploy` 不取消進行中的部署，避免舊版晚完成而蓋掉新版。
- PR 預覽（`website-preview.yml`）只用於同 repo 的 PR，fork 沒有 secrets。

### 10.5 prek（`website/prek.toml`）

- `src/components/ui/`、`routeTree.gen.ts` 不格式化也不 lint。
- `package.json` 不定義 `check` script，因為 `bun check` 會優先執行同名 script。

### 10.6 測試

- `bun test`：單元測試、`worker.ts`，以及 `docs/compete.md` 與 `History/Compete/` 一致（§7.7）、`community/modules.json` 符合 schema（§6.6）。
- `bun run e2e`：Playwright 以 `wrangler dev` 服務建置產物，淺色、深色各跑一次。檔名為 `*.e2e.ts`，避免被 `bun test` 載入。檢查每頁無 console 錯誤（含 CSP 違規）、mermaid 有渲染、Benchmark 圖表、搜尋、§8 的協商、§10.3 的 header 與 `/modules.json` 的 ETag。
