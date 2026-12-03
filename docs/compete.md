# 與其他播放器比較

> Flow 與 IINA、mpv、VLC、QuickTime Player 播放同一支影片的資源用量

- 數據為 p50，僅供參考。
- QuickTime Player 功能少得多（不支援 MKV、字幕、shader），僅供參考。
- 方法與判讀（如 QuickTime Player 的 GPU 為何接近 0）見 [Benchmark](benchmark.md#競品比較)。

<!-- 標記之間由 `bun --cwd website run compete-doc` 產生（`compete --record` 會執行），勿手改。 -->
<!-- compete:start -->

## m4-max

- Apple M4 Max（Mac16,6）、macOS 27.3 (26C5035r)
- Flow 0.0.0、IINA 1.5.1、mpv 0.42.0、VLC 3.0.24、QuickTime Player 10.5
- 螢幕：Color LCD 1512 x 982 @ 120.00Hz
- 2026-11-19、commit [`ca015ec`](https://github.com/xlanstar/flow/commit/ca015ec08b894fe518dc93c0be75af67bfe9fb8d)、[原始紀錄](../Benchmarks/History/Compete/m4-max.jsonl)

### 4K HEVC 10-bit HDR10 60p

<!-- chart bar scale=row sort=asc ref=Flow -->

| 指標                   |    Flow |    IINA |       mpv |     VLC | QuickTime Player（參考） |
| ---------------------- | ------: | ------: | --------: | ------: | -----------------------: |
| 每幀指令數             |  3.14 M |  12.5 M |      14 M |  9.36 M |                   5.83 M |
| CPU 能耗               |   19 mW |   54 mW |    129 mW |   54 mW |                    31 mW |
| CPU                    |   18.3% |   51.6% |     40.7% |   25.9% |                    27.9% |
| GPU（含 WindowServer） |   12.3% |   27.4% |     37.8% |   7.66% |                    4.57% |
| 記憶體                 | 281 MiB | 882 MiB | 1,124 MiB | 388 MiB |                 53.4 MiB |

### 1080p H.264 23.976p

<!-- chart bar scale=row sort=asc ref=Flow -->

| 指標                   |    Flow |    IINA |     mpv |     VLC | QuickTime Player（參考） |
| ---------------------- | ------: | ------: | ------: | ------: | -----------------------: |
| 每幀指令數             |  3.24 M |  9.13 M |  13.5 M |  8.96 M |                   8.07 M |
| CPU 能耗               |    7 mW |   19 mW |   56 mW |   24 mW |                    16 mW |
| CPU                    |   10.4% |   23.9% |   22.8% |   14.3% |                    17.9% |
| GPU（含 WindowServer） |   5.52% |   11.1% |   10.2% |    3.3% |                    2.09% |
| 記憶體                 | 271 MiB | 618 MiB | 788 MiB | 370 MiB |                 49.7 MiB |

<!-- compete:end -->
