# 與其他播放器比較

> Flow 與 IINA、mpv、VLC、QuickTime Player 播放同一支影片的資源用量

- 數據為 p50，僅供參考。
- QuickTime Player 功能少得多（不支援 MKV、字幕、shader），僅供參考。
- 方法與判讀（如 QuickTime Player 的 GPU 為何接近 0）見 [Benchmark](benchmark.md#競品比較)。

<!-- 標記之間由 `bun --cwd website run compete-doc` 產生（`compete --record` 會執行），勿手改。 -->
<!-- compete:start -->

## m4-max

- Apple M4 Max（Mac16,6）、macOS 27.3 (26C5035r)
- Flow 0.0.0、IINA 1.5.2、mpv 0.42.0、VLC 3.0.24、QuickTime Player 10.5
- 螢幕：Color LCD 1512 x 982 @ 120.00Hz
- 2026-12-03、commit [`7fce1c8`](https://github.com/xlanstar/flow/commit/7fce1c82ea46c0ae036200e07e628e5fcd9483af)、[原始紀錄](../Benchmarks/History/Compete/m4-max.jsonl)

### 4K HEVC 10-bit HDR10 60p

<!-- chart bar scale=row sort=asc ref=Flow -->

| 指標                   |    Flow |    IINA |       mpv |     VLC | QuickTime Player（參考） |
| ---------------------- | ------: | ------: | --------: | ------: | -----------------------: |
| 每幀指令數             |  3.16 M |  12.4 M |    13.9 M |  9.32 M |                   5.86 M |
| CPU 能耗               |   13 mW |   52 mW |    128 mW |   56 mW |                    29 mW |
| CPU                    |   19.4% |   50.4% |     37.3% |     24% |                    26.8% |
| GPU（含 WindowServer） |   12.3% |   27.4% |     35.8% |   7.44% |                    3.28% |
| 記憶體                 | 279 MiB | 878 MiB | 1,120 MiB | 390 MiB |                 49.2 MiB |

### 1080p H.264 23.976p

<!-- chart bar scale=row sort=asc ref=Flow -->

| 指標                   |    Flow |    IINA |     mpv |     VLC | QuickTime Player（參考） |
| ---------------------- | ------: | ------: | ------: | ------: | -----------------------: |
| 每幀指令數             |  3.36 M |  8.99 M |  13.3 M |  8.88 M |                      8 M |
| CPU 能耗               |    7 mW |   18 mW |   56 mW |   24 mW |                    15 mW |
| CPU                    |    9.8% |   22.4% |   19.5% |   12.9% |                    16.5% |
| GPU（含 WindowServer） |   5.91% |   10.3% |   9.84% |   3.26% |                    1.43% |
| 記憶體                 | 268 MiB | 610 MiB | 809 MiB | 371 MiB |                 46.1 MiB |

<!-- compete:end -->
