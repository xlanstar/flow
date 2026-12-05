# 支援格式

> Flow 能播放的檔案格式、影像與音訊編碼。

## 檔案格式

| 格式 | 副檔名 |
| --- | --- |
| MPEG-4 | `.mp4`、`.m4v`、`.m4a` |
| QuickTime | `.mov` |
| Matroska | `.mkv`、`.mka` |
| WebM | `.webm` |
| MPEG-TS | `.ts`、`.m2ts`、`.mts` |
| AVI | `.avi` |
| FLV | `.flv` |
| Ogg | `.ogg`、`.oga`、`.opus` |
| FLAC | `.flac` |
| MP3 | `.mp3` |
| AAC（ADTS） | `.aac` |
| WAV | `.wav` |
| HLS | `.m3u8` |

可開啟本機檔案與 `http`、`https`、WebDAV（`dav`、`davs`）、SMB（`smb`）網址；網址可含使用者與密碼（如 `smb://user:pass@nas.local/share/movie.mkv`）。

- HLS：`http`、`https` 網址或本機的 `.m3u8` playlist，segment 為 MPEG-TS 或 fMP4；有多個畫質時播放頻寬最高者。直播沒有時長，無法改變播放位置。不支援加密（AES-128、SAMPLE-AES）的 HLS，也不顯示其 WebVTT 字幕。

## 影像

| 編碼 | 支援範圍 |
| --- | --- |
| H.264（AVC） | 8-bit 與 10-bit，4:2:0、4:2:2、4:4:4 與單色；Baseline、Main、High 以硬體解碼，High 10、High 4:2:2、High 4:4:4 以軟體解碼 |
| HEVC（H.265） | 8-bit、10-bit 與 12-bit，Main、Main 10、Main 12、Main Still Picture；Range Extensions 的 4:2:2、4:4:4 與單色；12-bit 以軟體解碼 |
| ProRes | 422 Proxy、422 LT、422、422 HQ、4444、4444 XQ（不含 ProRes RAW） |
| VP9 | 8-bit、10-bit 與 12-bit；Profile 0、2 的 8／10-bit 4:2:0 以硬體解碼，12-bit 與 Profile 1、3（4:2:2、4:4:4）以軟體解碼 |
| AV1 | 8-bit、10-bit 與 12-bit；Main（4:2:0、單色）、High（4:4:4）、Professional（4:2:2 與 12-bit）；Main 在有 AV1 硬體解碼器的晶片（M3 起）以硬體解碼，其餘以 dav1d 軟體解碼；套用 film grain；MP4、MKV、WebM、FLV |
| VP8 | 軟體解碼 |
| MPEG-1、MPEG-2 | 4:2:0 與 4:2:2（MPEG-2 4:2:2 Profile），軟體解碼 |
| MPEG-4 Part 2 | Simple、Advanced Simple（含 B 幀），軟體解碼 |

- 優先以硬體解碼，CPU 負擔低、省電；沒有 ProRes 硬體解碼器的晶片以系統的軟體解碼器播放 ProRes。
- 硬體不支援的編碼與格式以 FFmpeg 或 dav1d 的軟體解碼器播放；硬體解碼器無法建立或解碼中失敗時，H.264、HEVC、VP9、AV1 也改以軟體解碼繼續播放。
- HEVC 4:2:2、4:4:4 在沒有對應硬體解碼器的晶片上以軟體解碼（M4 Max 有）。
- 交錯式（PAFF、MBAFF）的 H.264 以軟體解碼：硬體解碼器不接受（M4 Max）。交錯式影片依原樣逐幀顯示，不反交錯。MP4、MOV 與 MPEG-TS 中 soft telecine（3:2 pulldown 旗標）的 H.264、MPEG-2 影片幀率為 23.976 fps，60 Hz 與 120 Hz 螢幕上每幀依 3:2 顯示；MKV 中的同樣播放，但刷新率依其容器的幀率。
- ProRes 4444 保留 12-bit；alpha 通道不顯示，畫面視為不透明。
- HDR10 與 HLG 影片在支援 EDR 的螢幕上以 HDR 亮度顯示，由系統依螢幕能力與亮度做 tone mapping；一般螢幕上轉為 SDR 顯示。
- 影片中的旋轉與像素長寬比會自動套用。
- RGB 編碼的 H.264（High 4:4:4 Predictive）、HEVC、VP9（Profile 1、3）與 AV1（8-bit 至 12-bit，H.264 至 10-bit）以軟體解碼；HEVC 在有 4:4:4 硬體解碼器的晶片上以硬體解碼。
- 不支援 ProRes RAW、Theora、12-bit 以上的 H.264、14-bit 以上、MPEG-TS 中的 AV1，以及 VP9 的 4:4:0。

## 音訊

| 編碼 | 說明 |
| --- | --- |
| AAC | 最常見的影片音訊；含 MPEG-TS 中的 LATM（部分 DVB、ISDB-Tb 廣播） |
| ALAC | Apple 無損 |
| MP3 | |
| FLAC | 無損 |
| Opus | |
| Vorbis | |
| PCM | 未壓縮，含 Blu-ray LPCM |
| AC-3 | Dolby Digital |
| E-AC-3 | Dolby Digital Plus（不含 Atmos 的物件音訊） |
| DTS | 含 DTS-HD Master Audio、DTS Express |
| TrueHD | Dolby TrueHD（不含 Atmos 的物件音訊） |

- 多聲道音訊會降混為立體聲播放。

## 字幕

| 格式 | 說明 |
| --- | --- |
| ASS／SSA | MKV 內嵌；樣式與特效完整呈現 |
| SRT（SubRip） | MKV 內嵌 |
| WebVTT | MKV、WebM 內嵌 |
| mov_text | MP4／MOV 內嵌的文字字幕（tx3g） |

- 播放時依系統的偏好語言選擇字幕軌，都不符合時顯示有預設旗標的字幕軌（見[軌道選擇](architecture/subtitles.md#軌道選擇)），可在 `Subtitles` 選單、以 J／⇧J 或 `sub.track` 選擇其他軌或關閉（見 [`properties.md`](properties.md#字幕)）。HDR 影片中的字幕以 SDR 白的亮度顯示。
- MKV 附帶的字型用於 ASS 字幕；其餘字型取自系統。
- 不支援點陣字幕（PGS、VobSub），也不支援外掛字幕檔。

## 播放規則

- 檔案有多條影像或音訊軌時，播放標為預設的那一條，否則播放第一條，不能切換。
- 影像編碼不支援但音訊支援時，只播放聲音；反之只播放畫面。兩者都不支援時，Flow 會顯示無法播放的原因。播放中音訊無法繼續解碼時，同樣只播放畫面。
- 檔案部分損壞時，Flow 會略過損壞的片段繼續播放。
