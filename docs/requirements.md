# Flow 需求清單

> 依分類排列；`[x]` 表示完成，「— 待規劃」表示尚無規劃與設計。架構見 [`architecture.md`](architecture.md)。

## PLAY 播放

- [x] PLAY-01 以 FFmpeg demux + VideoToolbox 硬解播放 MP4／MOV
- [x] PLAY-02 開啟本機檔案（選單、拖放）
- [x] PLAY-03 播放、暫停、seek、音量、速度
- [x] PLAY-04 MKV 等其他容器與軟解編碼（dav1d、libavcodec）
- [ ] PLAY-05 網路來源（SMB／WebDAV／HTTP／HLS）
- [x] PLAY-06 進度列縮圖預覽
- [x] PLAY-07 音訊響度正規化
- [ ] PLAY-08 播放清單：自動接續同資料夾的下一集、上一個／下一個 — 待規劃
- [ ] PLAY-09 音軌與影片軌選擇、載入外掛音軌 — 待規劃
- [ ] PLAY-10 章節：讀取、跳轉、進度列標記 — 待規劃
- [x] PLAY-11 逐幀前進／後退
- [ ] PLAY-12 截圖（可選是否含字幕） — 待規劃
- [ ] PLAY-13 音訊延遲（`audio.delay`）與輸出裝置選擇 — 待規劃
- [ ] PLAY-14 多聲道與空間音訊（AirPods 頭部追蹤） — 待規劃
- [ ] PLAY-15 網路影片網址（經 yt-dlp 解析） — 待規劃
- [ ] PLAY-16 音訊 passthrough（AC-3／E-AC-3／DTS 經 HDMI／光纖送到擴大機）
- [ ] PLAY-17 循環播放：單檔、播放清單、A-B 區段 — 待規劃
- [ ] PLAY-18 光碟：DVD（`VIDEO_TS`）、Blu-ray（`BDMV`）資料夾與 ISO — 待規劃
- [ ] PLAY-19 等化器 — 待規劃
- [ ] PLAY-20 音訊濾鏡（如動態範圍壓縮） — 待規劃
- [ ] PLAY-21 MKV 的 edition、ordered chapters 與 linked segments — 待規劃

## VID 影像

- [x] VID-01 Metal 顯示，等比縮放、旋轉
- [x] VID-02 HDR（HDR10／HLG）以 EDR 正確顯示
- [x] VID-03 RenderNode 執行（hook 排程、暫存紋理）
- [x] VID-04 內建高品質縮放器（供 PIPE-05 選用）
- [x] VID-05 內建銳化
- [x] VID-06 統計 OSD（解碼、色彩、丟幀、GPU 時間）
- [ ] VID-07 Dolby Vision（P5／P8）
- [x] VID-08 Frame Graph runtime
- [x] VID-09 色彩調整（亮度、對比、彩度、Gamma）
- [ ] VID-10 反交錯 — 待規劃
- [ ] VID-11 裁切、縮放、平移與長寬比覆寫 — 待規劃
- [ ] VID-12 依影片幀率切換顯示器刷新率

## SUB 字幕

- [x] SUB-01 內嵌字幕軌選擇
- [x] SUB-02 字幕渲染（SRT、ASS）
- [x] SUB-03 字幕延遲、大小與位置調整
- [ ] SUB-04 外掛字幕載入（拖放、自動匹配同名檔）
- [ ] SUB-05 字幕編碼偵測（Big5、GBK、Shift_JIS 等） — 待規劃
- [ ] SUB-06 雙字幕（主、副字幕同時顯示）
- [ ] SUB-07 點陣字幕渲染（PGS、VobSub）
- [ ] SUB-08 線上搜尋與下載字幕 — 待規劃
- [ ] SUB-09 文字字幕樣式（字型、顏色、外框、陰影、背景）與 ASS 樣式覆寫 — 待規劃

## AI 神經網路

- [ ] AI-01 神經網路超解析
- [ ] AI-02 神經網路降噪
- [ ] AI-03 依 GPU 預算自動切換品質（Governor）
- [ ] AI-04 內建補幀（不需外部 VapourSynth plugin） — 待規劃

## PIPE 渲染管線自訂

- [x] PIPE-01 匯入 mpv 相容 GLSL 使用者 shader（`.glsl`）
- [x] PIPE-02 匯入 Metal 使用者 shader（`.metal`，依 Flow Shader ABI）
- [x] PIPE-03 GLSL 與 Metal shader 可混排（`render.user-shaders`）
- [x] PIPE-04 播放中調整節點參數（含 `//!PARAM`），即時生效
- [x] PIPE-05 選擇單選 hook 的實作：縮放器、tone mapping、dither
- [x] PIPE-06 切換縮放光域（`render.scale-light`）
- [x] PIPE-07 編輯 Frame Graph：加入、移除、排序、bypass 節點
- [x] PIPE-08 VapourSynth 腳本節點（`.vpy`）
- [x] PIPE-09 shader 編譯失敗、hook 未觸發、逾時 bypass 時提示，播放不中斷
- [x] PIPE-10 檢視編譯後的處理流程：各節點的位置、略過原因、pass 與耗時
- [x] PIPE-11 SVP Manager 補幀：SVP 經 mpv 相容的 JSON IPC 控制，設定檔在 SVP 中選擇

## MOD 模組

- [ ] MOD-01 第三方模組：以 C ABI 在行程內載入，不限語言，能力涵蓋 Module API
- [x] MOD-02 Swift SDK（FlowModuleSDK）
- [ ] MOD-03 安裝、升級與解除安裝模組：`.flowmodule` 檔案或 GitHub URL
- [ ] MOD-04 Community Modules 清單，從設定視窗快速安裝
- [x] MOD-05 模組開發工具 `flow-module`，經 Homebrew 安裝
- [ ] MOD-06 外部模組造成崩潰時停用該模組並提示

## PLAT 平台

- [x] PLAT-01 macOS App
- [x] PLAT-02 Now Playing、媒體鍵
- [ ] PLAT-03 App Intents／捷徑
- [x] PLAT-04 「關於」視窗顯示授權與第三方聲明
- [x] PLAT-05 發行：GitHub Release（DMG，Developer ID 簽章與 notarization，附 LGPL 元件對應原始碼）與 Homebrew Cask
- [x] PLAT-06 MCP server：AI agent 透過 Command／Property 控制播放器、讀取狀態與統計
- [x] PLAT-07 鍵盤快捷鍵
- [ ] PLAT-08 播放中防止螢幕與系統休眠 — 待規劃
- [ ] PLAT-09 檔案關聯（「打開方式」）與 URL scheme — 待規劃
- [ ] PLAT-10 觸控板手勢（滑動 seek、調整音量） — 待規劃
- [ ] PLAT-11 VoiceOver 與鍵盤操作的無障礙支援 — 待規劃
- [ ] PLAT-12 檢查新版本並提示（不自動更新） — 待規劃
- [ ] PLAT-13 Dock 選單與「檔案 > 打開最近使用」列出最近播放 — 待規劃
- [x] PLAT-14 命令列工具：從終端機開檔，或對執行中的 Flow 執行 Command

## CFG 設定

- [x] CFG-01 設定檔分層合併（預設 < 使用者 < 單檔 < 執行期）
- [x] CFG-02 手改 `settings.json`，存檔後即時生效
- [x] CFG-03 `input.conf` 按鍵綁定
- [x] CFG-04 設定視窗直接讀寫 `settings.json`，保留手寫註解與順序

## UI 介面

- [x] UI-01 控制列可拖動並記住位置
- [x] UI-02 Header 隨控制列自動顯示、隱藏（含視窗按鈕）
- [x] UI-03 雙擊影片區進入、退出全螢幕
- [x] UI-04 控制面板：播放中調整色彩、字幕等常用設定
- [x] UI-05 設定視窗
- [x] UI-06 i18n 多語言（String Catalog）
- [x] UI-07 設定視窗快捷鍵頁面
- [ ] UI-08 未開啟影片時啟動顯示歡迎視窗（開啟檔案、最近播放） — 待規劃
- [ ] UI-09 操作回饋 OSD（音量、seek、速度、軌道切換） — 待規劃
- [ ] UI-10 視窗置頂；縮放到原尺寸的 50%／100%／200% — 待規劃
- [ ] UI-11 迷你播放器與純音訊模式 — 待規劃
- [x] UI-12 設定視窗模組頁面：啟用、停用模組並顯示其狀態

## LIB 媒體庫

- [x] LIB-01 播放紀錄與續播
- [ ] LIB-02 媒體庫

## PERF 效能

- [x] PERF-01 4K HDR HEVC 60fps 播放 CPU（含 `VTDecoderXPCService`）< 16%（M4 Max）
- [ ] PERF-02 App 未執行時啟動到首幀 < 300ms
- [ ] PERF-03 8K HEVC／AV1 流暢播放（硬體支援時）
- [x] PERF-04 暫停時不渲染、不耗電
- [x] PERF-05 Benchmark 基礎設施：`FlowMetrics`、package-benchmark、size 報告
- [x] PERF-06 CI 斷言 `DisplayPlan` pass 數與 zero-copy
- [x] PERF-07 Minimal 情境 baseline 與抽象化稅預算
