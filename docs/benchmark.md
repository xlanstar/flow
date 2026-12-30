# Benchmark

> How Flow keeps CPU, memory, binary size, pass count, and zero-copy under control.

This page holds the design and the rules; exact metrics, scenarios, and thresholds live in the code (see [Infrastructure](#infrastructure)). See also the [performance requirements](requirements.md#perf-performance) and [Observability](architecture.md#observability).

## Principles

- **Count structure.** Pass counts, copies, and allocations come from counters and are compared exactly, not inferred from timings.
- **Gate by noise.** Deterministic metrics are hard gates. Measured ones are compared with budgets and a baseline on the gate machine.
- **Minimal is the reference.** The scenario with only the modules playback needs (`Scenario.minimal`) stays forever, to measure the [abstraction tax](#abstraction-tax).
- **One tool.** [package-benchmark](https://github.com/ordo-one/benchmark) does all measuring, gating, and reporting, except for the report-only [compositing](#compositing) and [shader](#shader) probes.
- **Measure what ships.** Playback uses the app's composition root, and size uses the release build.

## Metrics

| Kind | Examples | Gate |
| --- | --- | --- |
| Deterministic | Pass count, zero-copy counters, hot path allocations, binary size | Equal, or within a fixed limit |
| Low noise | Instructions per frame, decoded surface bytes | Regression against the baseline |
| Data plane allocations | `engineThreadsMallocs` | 0 while paused or ended. While playing, only growth is gated: the rest come from the system and FFmpeg |
| Measured | CPU%, footprint, wakeups, first frame, pacing | Budget, and the baseline where noise allows |

Values are integers: fractions carry an `X100` suffix, and the unit is the name's suffix (`Bytes`, `Microseconds`), which the website formats by. Lower is better unless declared otherwise. `threads.<name>.` and `processes.<name>.` attribute a metric, `total` before CPU, instructions, or power includes external processes, and `environment.` is only recorded.

## Categories

Subcommands of `scripts/bench.sh`; see its `--help`.

| Category | Measures | Gate |
| --- | --- | --- |
| `size` | The shipped app, and dylibs that add launch work | Baseline |
| `micro` | Hot path components and graph compilation | Allocations exactly, instructions against the baseline; wall clock is only shown |
| `playback` | Playback [scenarios](#scenarios-and-corpus) | Deterministic metrics, budgets, baseline |
| `launch` | Flow.app on screen until its [first frame](#pause-first-frame-and-pacing) | Budgets |
| `compete` | [Other players](#comparison-with-other-players) | None |

The probes run directly: `swift run -c release --package-path Benchmarks Compositing` or `ShaderBench`.

A `micro` sample lasts at least 10 µs and ideally 100 µs, since measuring adds about 0.5 µs. Exceptions are benchmarks that compare the allocations of each call or must start idle.

## Structural metrics

Pass count, zero-copy, and doing nothing while paused or ended are invariants. CI checks them on the shipped player with `StructureTests` in `Packages/Composition/Tests` (`--traits Metrics`); `playback` only confirms them on longer clips.

### Pass count

The passes the runtime encodes per frame (`PlayerStatistics.display`) must equal the plan's (`planPassCount`). `DisplayCost` estimates the bytes read and written per frame, a deterministic proxy for GPU cost: read it before GPU time when looking for a regression.

### Zero-copy

- **Counters**: `FlowMetrics.Counter`, compiled in by the package trait `Metrics`. The release app leaves it off, so the calls disappear.
- **Steady state**: nothing is copied after warmup. Textures are made only for surfaces new to the decoder's pool, one per plane, and the pool is bounded.
- **Identity**: the first pass must sample the decoder's own IOSurface. The runtime checks every frame and counts mismatches in `DisplayCounters.surfaceMismatches`.
- **Lint**: `scripts/check-zero-copy.sh` (prek) forbids CPU pixel access and GPU readback or upload in module sources. Exceptions go in `scripts/zero-copy-allowlist` with a reason.

## Measurement

### CPU

- **Instructions per frame** show regressions, because they are low noise. The total with external processes is gated too.
- **CPU%** only has budgets. The same work on slow E-cores can read several times higher while using less energy. The share of time on P-cores explains its changes.
- **External processes**: VideoToolbox decodes in `VTDecoderXPCService`, which PERF-01 includes. Every instance started after the worker counts, even another client's, so instance counts and start times are recorded (`environment.vtDecoder*`).

### GPU

GPU time is only recorded: the clock follows load, so the same work differs by 20-45% between baselines. Pass count and `DisplayCost` (`DisplayGraphTests`) gate the workload, and budgets on dropped and [late frames](architecture/engine.md#clock-and-av-sync) gate whether the GPU keeps up.

### Memory

- **Graphics memory** is split from the footprint and not gated. The driver allocates it per process by the kinds of commands used, and frees it only once the GPU is idle.
- **Decoded surfaces** belong to `VTDecoderXPCService`, so the pool is estimated from the surfaces the presenter holds. `MTLDevice.currentAllocatedSize` counts a surface once per plane and cannot be used.
- **Allocations** are counted per thread through libmalloc's `malloc_logger`, in a separate window after the measured one because the hook slows every allocation. Threads that used no CPU count 0.

### Binary size

- **Subject**: Flow.app from a Release archive, without the DMG. The main executable, each framework and resource, and each metallib are recorded separately, and the link map gives the size per package.
- **Launch work**: `executable.extraDylibCount` counts the dylibs the main executable links directly that AppKit does not load itself (PERF-02). AppKit's set is its dependency closure in the shared cache and depends on the macOS version.
- The gate compares only the count, so swapping one dylib for another passes. Review a commit that changes linking against `executable.extraDylibs` in the size report.

### Pause, first frame, and pacing

**Pause (PERF-04).** While paused or ended there are no submissions or vsync callbacks, and engine threads use no CPU and allocate nothing.

**First frame (PERF-02).** Playback measures the engine's part: the first open in a process. `launch` measures the whole app, from process creation to the first `Present` on screen, and splits the stages by signposts.

- `warm`: the app is not running and its files are cached. This is the 300 ms of PERF-02.
- `cold`: `sudo purge` empties the file cache before each launch. Most of the time is dyld and file reads, so its budget only guards against regressions.
- The screen must be unlocked and the window visible. `FLOW_BENCH_APP` can point at an older build; stages it lacks are left out.
- `launch --record` on the gate machine appends to `History/Launch/`, even over budget. The website's cold launch number comes from there.

**Seek.** Exact seeks like the arrow keys, from the command to the target frame.

**Module reselection.** VideoToolbox is [disabled and enabled](architecture/modules.md#enabling-and-disabling) while playing. Measured from setting `modules.disabled` to the new decoder's first frame, plus the longest time one frame stayed on screen. Switches happen at fixed playback positions over 1 s from a keyframe, so each decodes the same span.

**Pacing.** Computed from the times frames are shown; offscreen, from GPU completion rounded to the virtual vsync.

- **Jitter** is the distance from whole refreshes, so 3:2 cadence counts 0, and so do repeated or skipped frames.
- **Cadence breaks** (`cadenceBreaks`) count those: frames off the p/q refreshes per frame (q is 1 or 2) that [display-resample](architecture/engine.md#clock-and-av-sync) plans. With `video.sync=audio`, 119.88 fps on 120 Hz repeats a frame about every 8 s; display-resample repeats none. A late virtual vsync also skips refreshes, so the gate is a small budget.

## Scenarios and corpus

A scenario is a usage state (open, play, pause, seek, module reselection, end of file) and exists only for measured metrics; invariants belong in tests. PERF-01, PERF-02, and PERF-04 have one, and a new PERF requirement needs one. Names are `state-resolution+rate-codec[-sw][-variation]`, where `sw` is software decoding and the variation names the difference from the reference. Each iteration runs in a new process and measures only the window after warmup.

Videos are not committed. `Benchmarks/Corpus/corpus.json` lists them:

- `generated`: noise clips from `scripts/make-fixtures.sh --bench`, used by the scenarios.
- `url`: real videos with a license that allows it, such as Blender's CC-BY films. `scripts/fetch-corpus.sh` downloads them to `Benchmarks/Corpus/.cache/` and deletes any that do not match `sha256`. For a new item, set `sha256` to null, run with `--print-sha256`, and record the result.

| Content | Used for |
| --- | --- |
| 1080p H.264 SDR 23.976p, GOP up to 10 s | Minimal, end of file, seek, module reselection |
| 4K HEVC 10-bit HDR10 60p | PERF-01, PERF-02, PERF-04 |
| 1080p H.264 SDR 119.88p, as frame interpolation outputs | Sync on 120 Hz |

Other scenarios are read against Minimal (`play-1080p24-h264`) unless noted:

| Scenario | Difference |
| --- | --- |
| `play-1080p24-h264-sync-audio` | `video.sync=audio` instead of display-resample |
| `play-1080p24-h264-120hz`, `play-1080p120-h264-120hz` | 120 Hz display, 20 s window; 5 and 1 refreshes per frame |
| `play-1080p24-prores` | ProRes 422 Proxy, output as 16-bit `p216` |
| `play-1080p24-h264-sw` | Decoded by libavcodec |
| `play-1080p24-h264-ts` | MPEG-TS; Demux rewrites Annex B to length prefixes |
| `play-1080p24-h264-ac3` | AC-3 5.1 downmixed to stereo |
| `play-1080p24-av1` | AV1 on VideoToolbox; skipped without an AV1 decoder |
| `play-1080p24-av1-sw`, `-sw-grain` | dav1d, without and with film grain; against `play-1080p24-h264-sw` |
| `play-1080p24-h264-movtext`, `-mkv-ass` | A cue every 2 s through `FlowLibass`: mov_text in MP4, ASS in Matroska |
| `play-1080p24-h264-invert-node` | A Display Graph node at `main`, 3 passes |
| `play-1080p24-h264-frame-node` | A Frame Graph node that forwards its input: the cost of the Frame Graph itself |
| `play-1080p24-h264-metal-frame-node` | A Frame Graph node in a Metal 4 segment, `InvertFilterNode`; against `play-1080p24-h264-frame-node` |
| `play-1080p24-h264-interpolation` | Frame interpolation to 59.94 fps by the simplest node, `BlendFilterNode`: the segment's window, times, and passed frames, and a longer read-ahead; against `play-1080p24-h264-metal-frame-node` |
| `seek-1080p24-h264-interpolation` | Exact seeks with it, which must not draw the outputs before the target; against `seek-1080p24-h264` |
| `play-1080p24-h264-lanczos-4k` | `render.scale=auto` with `FlowEffects`: Lanczos to 4K, 2 passes |
| `play-2160p60-hevc-hdr10-bt2390` | Tone mapping in the graph, still 1 pass; against `play-2160p60-hevc-hdr10`, with the same PERF-01 budget |

Software decoding writes each frame once on the CPU, so `sw` scenarios do not gate `cpuPixelAccess`; subtitle scenarios gate only the video's zero-copy and pass count. Interpolation does not gate pool misses: a few buffers of its longer read-ahead are still new to the display in the window. Frame Graph tasks run on the cooperative pool: their CPU is in `threads.other`, and their allocations are not in `engineThreadsMallocsPerFrame`.

## Infrastructure

| What | Where |
| --- | --- |
| Metrics | `PlaybackWorkload/PlaybackMetrics.swift`, `Launch/LaunchMetrics.swift`, `Compete/CompeteMetrics.swift`, `FlowMetrics.Counter` |
| Scenarios | `PlaybackWorkload/Scenario.swift`; `Benchmarks.swift` of `Launch` and `Compete` |
| Thresholds | `Thresholds/` (budgets and exact counts); against the baseline, `PlaybackMetrics`, `Scenario`, and `Benchmarks.swift` of `Micro` and `Size` |
| Corpus | `Corpus/corpus.json`, `Support/Corpus.swift` |
| Environment checks | `Support/Environment.swift` |
| `History/` format | `scripts/bench/summarize.jq` |

Paths without `scripts/` are in `Benchmarks/`, a separate SwiftPM package that does not ship.

- **Entry point.** Always use `scripts/bench.sh`: it handles the build, plugin sandbox, malloc interposer, processes, reruns, and baselines.
- **One process per iteration.** Playback runs each iteration in its own `PlaybackWorker`. In a shared process, the heap of earlier iterations raised the footprint by about 30%, and medians moved by up to 14%.
- **Foreground role.** Without an app role, every QoS above default gets the same priority and Render does not come before decoding. The worker takes the role of a foreground app; if that fails, the environment is invalid.
- **No malloc interposer in Playback.** It conflicts with frees in AVAudioEngine and Foundation, so Playback is built apart and `MallocCounter` counts instead.
- **`OffscreenPresenter`** renders to IOSurfaces on a virtual vsync, 60 Hz and 1080p by default, so Playback needs no screen. It behaves like `MetalLayerPresenter`: a timer brings the first frame at once ([Threads and components](architecture/rendering.md#threads-and-components)), then callbacks stay on a fixed refresh grid. Drawable and compositing costs differ, so `launch`, `compete`, and the compositing probe measure on screen.
- **Statistics.** Frames, passes, and surfaces come from `PlayerAPI.statistics`, as in front ends ([Statistics](architecture/player-api.md#statistics)). Per-frame times come from `OffscreenPresenter`.
- **Module internals.** `micro` reaches them through `@_spi(Benchmark)` probes whose signatures use only contract types ([Visibility](architecture/packages.md#visibility)). Probes compile only with `Metrics` and call only shipped code.

## Baseline and gates

**Baseline.** The package-benchmark baseline is local; `History/` is committed. The local baseline gates only while it is the latest record in `History/`, otherwise only `Thresholds/` applies. Run `baseline` after changing machines, upgrading macOS or package-benchmark, cloning, or pulling a new record. The gate machine is an M4 Max (`m4-max`), and PERF requirements are accepted on it.

**Environment.** A failed check stops the measurement, and nothing is recorded. `size` needs no checks.

- AC power, Low Power Mode off, and nominal thermal state, checked before and after each benchmark. It does not wait to cool down.
- The process must not be demoted, as `taskpolicy` and launchd jobs that are not `Interactive` do.
- No settings or caches of the machine are read: benchmarks get a minimal environment and an empty home, which the apps they open inherit. Flow's user defaults are set aside during `launch` and `compete`. System-wide defaults and Metal's shader cache still apply.
- `playback`, `launch`, and `compete` need the built-in audio output. Other devices change the start time and IO period; Bluetooth headphones take about 270 ms to start.

**Verdicts.**

- **Deterministic metrics** must equal both `Thresholds/` and the baseline.
- **Budgets** are p90 limits in `Thresholds/`, written by hand, never with `thresholds update`. Requirements give their own numbers (PERF-01, PERF-02). Others are at least 1.2 times (allocations) or 1.5 times (CPU%, wakeups, latency) the worst p90 in `History/`, rounded up.
- **Measured metrics** compare medians and fail only if a rerun also regresses. Playback thresholds are at least 1.5 times the largest change of the median between records. Seek compares only the p90 of the first frame, as the p50 is noisier.
- **`micro`** varies more between processes than between samples. Each benchmark runs in 5 interleaved processes, and the one with the median instruction count is compared with the baseline; `Thresholds/` must hold in all 5.
    - Instruction thresholds are at least 3 times the noise: 1% or more for hot paths, 2% or more when every call allocates or enters a system framework. Noise is the p99.9 difference between the medians of any two groups of 5 processes of the same build.
    - libmalloc's cost follows the heap layout, so allocation-heavy benchmarks are noisier: `PictureOrder.parse.*` differs by up to 9%.
    - Allocation counts are compared at every percentile, but only up to p90 for code that allocates by design or runs beside a Swift task.
- Give a metric without a gate an explicit empty threshold; package-benchmark applies a default otherwise.

**Updating.** `scripts/bench.sh baseline` records without gating; commit `History/` on its own and have it reviewed. The tree must be clean apart from Markdown, unless `--allow-dirty`. A complete last run that passed on the same clean commit and toolchain is reused, unless `--fresh`.

To change the `History/` format, migrate the existing records with jq and update `website/src/lib/benchmark/`.

## Abstraction tax

- **Abstraction tax** is the cost of abstraction or refactoring that changes no feature. Every PR must meet its limits:
    - Minimal: the same passes, copies, and hot path allocations, and at most 2% more instructions per frame.
    - `totalBytes`: at most 50 KB more.
    - Dylibs loaded at launch beyond AppKit's: no change.
- **Feature cost** is what a new feature needs. It is recorded and reviewed instead of blocked. Scenarios that do not use the feature still pay no abstraction tax.
- Every release reviews the change in `totalBytes` (see the [release skill](../.agents/skills/release/SKILL.md)).

A new step or module needs a scenario, except a step that only adds per-pixel work to an existing pass, such as color adjustment. Its cost is below the noise of GPU time, so `DisplayGraphTests` covers it.

`micro` runs the same code registered directly and through the C ABI of [external modules](architecture/modules.md#external-modules):

- `SyntheticDecoder.decode.direct` and `.cABI`: neither allocates.
- `Metal4DisplayPipeline.render.node` and `.cABI`: the same allocations, and about 290 more instructions per frame (+0.5%) on an M4 Max.

### Feature cost

When a feature commit exceeds the `size` gate:

1. Record the increase and the reductions already made in the commit message. `scripts/bench.sh compare size` shows the change per package (`modules.*`) and in `totalBytes`; the size report lists new dylibs. Reductions include `-Osize` outside the data plane, `-disable-reflection-metadata` ([Optimization levels](architecture/packages.md#optimization-levels)), and dropping unused components.
2. Once `micro` and `playback` pass and the review accepts it, record a new [baseline](#baseline-and-gates). Later PRs are measured against it.

## Comparison with other players

`compete` plays the same clips in Flow.app, IINA, mpv, and VLC on the same machine; QuickTime Player does far less and is only a reference. The other players and the screen are outside Flow's control, so there is no gate.

- **Recording.** Before a major or minor release, `scripts/bench.sh compete --record` appends to `History/Compete/` and updates [the results](compete.md); commit both on their own. It refuses an invalid environment, an unplaced window, or a run without Flow.
- **Fairness.** Every player decodes with VideoToolbox, does not resume, and plays in a frontmost window of the same size, without the user's settings. Two exceptions: VLC's window also holds its control bar, and QuickTime Player keeps the user's settings and is started by AppleScript, which needs the Automation permission.
- **Isolation.** Each run plays its own copy of the clip, then restores the window settings and first-launch defaults it changed. QuickTime Player is sandboxed, so nothing is restored for it.
- **Reading.** Compare total instructions and energy; CPU% and GPU% follow scheduling and frequency. GPU includes `WindowServer`, which composites most players' pictures. QuickTime Player shows almost no GPU because the display hardware scans out its picture directly (see [Compositing](#compositing)). GPU numbers come from the IORegistry without root; the CPU of `WindowServer` needs root and is not measured.
- **A/B.** `FLOW_BENCH_APP_ARGUMENTS` adds launch arguments to Flow.app in `compete` and `launch`, but not with `--record`.

## Compositing

`Benchmarks/Compositing` shows whether `WindowServer` composites video on the GPU or the display hardware scans it out (direct compositing). It plays synthetic frames through `AVSampleBufferDisplayLayer`, Flow's engine in its own window (`--engine`), or Flow.app with different arguments (`--app`), or only samples the GPU (`--idle`). Usage is at the top of `main.swift`.

- **Verdict**: the GPU time of `WindowServer`. Direct compositing reads like a still screen, about 0.07% on an M4 Max. `numberOfFramesDisplayedUsingOptimizedCompositing` is only a hint: it counts SDR alone, even under a transparent title bar.
- **Full screen** on a 14-inch M4 Max: 8-bit and 10-bit SDR are scanned out directly. HDR10 also uses about 0% of `WindowServer`'s GPU, though the Metal HUD says Composited. SwiftUI windows, transparent title bars, and the statistics OSD do not prevent it; the menu bar does while it shows. See [Output color](architecture/rendering.md#output-color) for the 10-bit format.
- **Isolation**: a black window covers other apps. Use the round with the lowest `WindowServer` time, since other apps only add to it, and ignore the first round after launch, which reads high.

## Shader

`Benchmarks/ShaderBench` reports the GPU time per frame of the display pass and `FlowEffects` nodes, and how far their output moved. Usage is at the top of `main.swift`, cases in `Cases.swift`. Plans are compiled by `DisplayGraph` and drawn by the shipped encoder.

- **Method**: the synthetic source has gradients, detail, and noise, so nothing compresses away. After 300 ms of warmup, each command buffer draws about 4 ms of frames, each waiting for the previous one so single-pass and multi-pass cases compare.
- **Node cost** is the difference between two cases that differ only in the node, such as `scale.lanczos.1080p-up-2160p` and `display.nv12.1080p-up-2160p`.
- **Redraw**: cases starting with `redraw.` run only `redrawPasses` after the first frame (ADR 25).
- **`--gap-ms N`** skips the warmup and submits a frame every N ms, to measure a GPU that clocks down, as when a subtitle changes while paused.
- **`--out` and `--reference`** save each case's output and compare it with a saved one: largest and mean difference, PSNR, and differing pixels.
- **A/B**: `ab.py` alternates two builds over several rounds and compares their lowest values, which cancels clocks and other load. `--out` writes a Markdown table for the PR.
