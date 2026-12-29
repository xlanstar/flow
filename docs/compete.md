# Comparison with other players

> What Flow, IINA, mpv, VLC and QuickTime Player use to play the same video.

- Values are medians (p50), for reference only.
- QuickTime Player is a reference point: it does far less (no MKV or shaders).
- The [benchmark docs](benchmark.md#comparison-with-other-players) explain the method and how to read the numbers, such as why QuickTime Player's GPU is near 0.

<!-- `bun --cwd website run compete-doc` generates what is between the markers (`compete --record` runs it); do not edit it. -->
<!-- compete:start -->

## m4-max

- Apple M4 Max (Mac16,6), macOS 27.3 (26C5035r)
- Flow 0.0.0, IINA 1.5.2, mpv 0.42.0, VLC 3.0.24, QuickTime Player 10.5
- Display: Color LCD 1512 x 982 @ 120.00Hz
- 2026-12-03, commit [`7fce1c8`](https://github.com/xlanstar/flow/commit/7fce1c82ea46c0ae036200e07e628e5fcd9483af), [raw records](../Benchmarks/History/Compete/m4-max.jsonl)

### 4K HEVC 10-bit HDR10 60p

<!-- chart bar scale=row sort=asc ref=Flow -->

| Metric                       |    Flow |    IINA |       mpv |     VLC | QuickTime Player (reference) |
| ---------------------------- | ------: | ------: | --------: | ------: | ---------------------------: |
| Instructions per frame       |  3.16 M |  12.4 M |    13.9 M |  9.32 M |                       5.86 M |
| CPU power                    |   13 mW |   52 mW |    128 mW |   56 mW |                        29 mW |
| CPU                          |   19.4% |   50.4% |     37.3% |     24% |                        26.8% |
| GPU (including WindowServer) |   12.3% |   27.4% |     35.8% |   7.44% |                        3.28% |
| Memory                       | 279 MiB | 878 MiB | 1,120 MiB | 390 MiB |                     49.2 MiB |

### 1080p H.264 23.976p

<!-- chart bar scale=row sort=asc ref=Flow -->

| Metric                       |    Flow |    IINA |     mpv |     VLC | QuickTime Player (reference) |
| ---------------------------- | ------: | ------: | ------: | ------: | ---------------------------: |
| Instructions per frame       |  3.36 M |  8.99 M |  13.3 M |  8.88 M |                          8 M |
| CPU power                    |    7 mW |   18 mW |   56 mW |   24 mW |                        15 mW |
| CPU                          |    9.8% |   22.4% |   19.5% |   12.9% |                        16.5% |
| GPU (including WindowServer) |   5.91% |   10.3% |   9.84% |   3.26% |                        1.43% |
| Memory                       | 268 MiB | 610 MiB | 809 MiB | 371 MiB |                     46.1 MiB |

<!-- compete:end -->
