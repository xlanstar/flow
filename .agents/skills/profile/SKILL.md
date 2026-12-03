---
name: profile
description: Profiles Flow.app from the command line. Usage samples CPU, GPU, and memory of Flow, VTDecoderXPCService, and WindowServer during playback. CPU uses xctrace traces (signpost rates, per-thread cost, call trees). Memory uses memgraphs (leaks, retain cycles, heap growth, objects that outlive a session). Use when asked what playback costs, where Flow's CPU time or memory goes, whether a hot function is normal, whether Flow leaks during playback or file switches, or to compare cost before and after a change.
---

# Profile

Command-line CPU and memory profiling of Flow.app with the scripts in `scripts/`. CPU: sections 2–4. Memory: section 5. Usage: section 6.

## 1. Build

```sh
scripts/build.sh                   # build/release/Flow.app and Flow.xcarchive (dSYMs)
scripts/make-fixtures.sh --bench   # media for record.sh
```

Profile this Release app. It is ad hoc signed with no Hardened Runtime, so `xctrace` can attach to it.

The binary is stripped. `cpu_profile.py` symbolicates Flow frames with `atos` from the archive's dSYMs and warns when the UUID does not match. If it warns, re-record with the current build. FFmpeg frames stay as addresses, so compare them by binary only.

## 2. Record

```sh
T=$(.agents/skills/profile/scripts/record.sh --seconds 8 --high-frequency [--file PATH])
```

`record.sh` does the following:

1. Quits every running Flow.
2. Opens `--app` with the clip, retrying while LaunchServices returns error -600.
3. Waits `--warmup` seconds, then brings the app to the front and moves the window to the bottom-right of the main screen, leaving a 320×200 corner visible.
4. Attaches `CPU Profiler` with `os_signpost`.
5. Moves the window back, then prints the trace path under `tmp/profile/` and links `tmp/profile/latest.trace` to it.

If `DEVELOPER_DIR` is not set, it picks an Xcode whose `xctrace` can attach. Moving the window needs Accessibility access for the terminal; without it, the window stays in place. `--high-frequency` works only with templates that have a `highFrequency` option, such as `CPU Profiler`. See `--help` for all options.

- **Keep `--warmup` + `--seconds` shorter than the clip.** The bench clips are 20 s long. After EOF the trace is idle.
- **Keep the window's corner visible.** When the window is fully occluded, the display link stops and `Render` drops to 0/s. A visible corner is enough. Pass `--background` only when you want to measure that state.
- **Use `--high-frequency` for function-level questions.** It samples every 100k cycles instead of every 1M, which gives about 7x more samples.
- **Compare at least two recordings per side.** The same build can vary by up to 1.5x between recordings, depending on core placement and clock speed.

If you call `xctrace` directly:

- Use `open -n -a <absolute path>` with `--attach <pid>`. `--launch` is ambiguous, because several `Flow.app` copies share the bundle ID.
- On `Cannot find process` or `Error connecting to DTServiceHub`, set `DEVELOPER_DIR` to another Xcode: the one running `DTServiceHub` (`pgrep -lf DTServiceHub`), or one at least as new as macOS.
- `--recording-options` needs every option. Start from `--show-recording-options` and edit that.
- `Document Missing Template Error` on export means `xctrace` is still saving. Wait for it to exit.
- `--all-processes` adds `VTDecoderXPCService` and `WindowServer`, but it is large and slow to start. Start the recording first, then play.

## 3. Analyze

`scripts/cpu_profile.py` exports the trace and aggregates it. `TRACE` defaults to `tmp/profile/latest.trace`. Exports are cached in `TRACE.cache/` beside the trace, so only the first command per trace waits for `xctrace`. Every command takes `--process` and `--start`/`--end` in seconds from trace start. Rates divide by the span the data covers, which each header prints.

`summary`, `tree`, and `callers` also take:

- `--thread REGEX`
- `--per Render`: adds a cycles-per-frame column. It counts `Render` signposts over the same span as the samples, clipped to where Flow logs signposts.

`summary` also takes:

- `--binary REGEX`: lists only functions of matching binaries (whole name, e.g. `Flow`, `'AGX.*'`).
- `--width N` (default 120, 0 = off): shortens longer names by collapsing `<…>`, then `(…)`.

```sh
S=.agents/skills/profile/scripts/cpu_profile.py
$S timeline  "$T"                                         # 1. is playback steady, and when?
$S signposts "$T" --start 1                               # 2. rate and wall-time p50/p95/max per stage
$S summary   "$T" --start 1 --per Render                  # 3. threads, core types, binaries, top functions
$S tree      "$T" --focus 'Metal4DisplayPipeline.render' --per Render   # 4. callees of a function (--depth, --min)
$S callers   "$T" --focus '^swift_allocObject$'           # 5. who calls a hot leaf
```

1. **Check the state with `timeline` first.** In steady playback, `Render`/s and `Present`/s equal the content fps. `!` marks bins more than 10% off; typical causes are an occluded window, EOF, or pause. Pass the steady range as `--start`/`--end` to every later command, or re-record. Use `--bin 0.25` to inspect a spike.
2. **Go from the hot thread down.** For per-frame cost, add `--per Render`.

To read the trace in the GUI, run `open "$T"`.

### Common paths

These are the queries that come up almost every time. Add the steady `--start`/`--end` to each one.

```sh
$S tree     "$T" --thread Render --focus 'display_timer_callback' --depth 5 --min 1.5 --per Render  # per-frame render cost
$S summary  "$T" --thread Render --per Render                                           # Flow code vs driver
$S summary  "$T" --thread Render --binary Flow                                          # Flow functions only
$S callers  "$T" --thread Render --focus '^(_xzm_xzone_malloc_tiny|_xzm_malloc_tc|swift_allocObject)$' --depth 4  # allocations per frame
$S tree     "$T" --focus 'VideoDecoder.decode' --depth 3                                # decode submit
$S tree     "$T" --focus 'VTVideoDecoder.output' --depth 3                              # decode output
$S tree     "$T" --focus 'PresentationLog.presented' --depth 3                          # present callbacks
$S summary  "$T" --thread 'Main Thread'                                                 # UI work during playback
```

- **Per-frame render cost:** `display_timer_callback` covers `RenderLoop.vsync` and also `CAMetalLayer nextDrawable`, which is a sibling of vsync, not a child. Under vsync:
    - `Metal4DisplayPipeline.render`: `FrameSubmitter.begin`, `acquireSlot`, `planes`, `commit`, plus encoder creation and dispatch
    - `RenderLoop.advance` → `FrameSelector.select`

    The `/Render` column gives each node's cost per frame.

- **Flow code vs driver:** in _self by binary_, compare `Flow` with `AGXMetal*`, `IOGPU`, and `Metal`. Driver cost is fixed per encoder and pass, so reducing passes or encoders saves more than micro-optimizing Flow code.
- **Allocations:** Flow frames near the leaf are allocations on every frame.
- **Decode:**
    - `VideoDecoder.decode` → `VTVideoDecoder.submit` only submits. The decode itself runs in `VTDecoderXPCService`.
    - `VTVideoDecoder.output` → `FrameReorder.receive` runs on `sharedRootQueue`.
- **Present callbacks:** `PresentationLog.presented` → `PresenterBridge.frameDidPresent`.
- **UI work:** check the `Main` column in `timeline` first. Cost in every bin means UI work runs every frame; a spike in a single bin is a UI transition.
- **Before vs after a change:** run the same commands on both traces and compare cycles per frame over steady ranges. Use at least two recordings per side.
- **Allocation churn** (allocations that are freed again) is CPU cost: use the allocations query above. For counts, see section 5.

## 4. Interpret

- **Weights are CPU cycles, not time.** Only running threads are sampled, so waits cost nothing.
- **Percentages are relative to the selection.** Report absolute numbers: cycles/s and cycles per frame.
- **Signpost durations are wall time.** They include preemption and E-core clock speed. Use them for rates and outliers, and cycles for cost.
- **Run-loop frames are roots, not costs.** On `Flow.Render`, descend to `display_timer_callback` → `RenderLoop.vsync`. Only a high self weight in `__CFRunLoopRun` means the run loop is spinning.
- **Attach traces cover only Flow.** VideoToolbox decoding and compositing run in other processes.

Thread map:

| Thread                                                 | Work                                                            |
| ------------------------------------------------------ | --------------------------------------------------------------- |
| `Flow.Render`                                          | vsync, frame selection, display graph encode and commit         |
| `Flow.VideoDecode` / `Flow.AudioDecode` / `Flow.Demux` | submit to VT / FFmpeg audio decode / packet reading             |
| `com.apple.coremedia.sharedRootQueue.*`                | VT output callbacks and frame reorder                           |
| `com.apple.audio.IOThread.client`                      | audio render callback                                           |
| `Main Thread`                                          | AppKit/SwiftUI UI                                               |
| unnamed `Flow 0x…`                                     | GCD: presented callbacks, Metal completion, display link pacing |

## 5. Memory

The Allocations and Leaks templates cannot attach to this build because it has no `get-task-allow`. `xctrace export` has no table for them either. Use memgraphs instead: `leaks`, `heap`, and `malloc_history` read them offline.

```sh
M=($(.agents/skills/profile/scripts/record.sh --memgraph --seconds 12 --reopen 3))
A=${M[0]} B=${M[1]} Y=.agents/skills/profile/scripts/symbolicate.py
```

- `--memgraph` launches with `MallocStackLogging=lite`, which records stacks of live allocations. It snapshots after warmup (`A`) and after `--seconds` (`B`). `--forkCorpse` keeps playback running; each snapshot takes about 4 s.
- `--reopen N` reopens the clip N times in the same window, and each reopen replaces the session. Use it to look for leaks, because most leaks happen when a session tears down. Without it, you only measure steady-state growth.
- `--malloc-stacks full` also logs frees, which you need for churn counts and the peak. It is slower (about 8 s per snapshot) and the memgraphs are bigger. Never combine it with CPU profiling.
- Pipe output through `$Y` so Flow frames get symbols. Keep the header (no `-q`) for `-allBy*`.

```sh
footprint $A $B                                          # 1. where: Malloc vs IOSurface / graphics, A vs B
leaks -q --groupByType $B | $Y                           # 2. unreachable: ROOT CYCLE / ROOT LEAK, ownership tree + allocation stack
heap -q $B | awk '$NF ~ /^(Flow|BINARY)$/'               # 3. live Flow objects by type (count, bytes)
heap -q --diffFrom=$A $B -s | awk '$NF ~ /^(Flow|BINARY)$/'   #    allocated after A and still alive
malloc_history $B -q -callTree -invert -ignoreThreads 'TYPE' | $Y   # 4. who allocated TYPE
leaks -q --groupByType --referenceTree=TYPE $B           # 5. who holds TYPE (no regex anchors)
leaks -q --trace=$(heap -q --addresses=TYPE $B | grep -om1 '0x[0-9a-f]\{6,\}') $B | $Y  #    root path to one instance; 0 roots = leaked
```

1. **Start with `footprint`.** Most of Flow's memory is IOSurface and graphics (frames, textures), which `heap` and `leaks` do not see. If those grow, check the `CVPixelBuffer`, `IOSurface`, and `SurfaceTextureCache.Entry` counts in `heap`. Ignore `Performance Tool Data`, which is MallocStackLogging's own overhead.
2. **Leaks:** `leaks` finds only unreachable memory, including Swift retain cycles. Read the tree top-down: `__strong field -->` edges show the cycle, and the stack above it shows where the root was allocated. `leaks --diffFrom=$A $B` keeps only new leaks. Ignore Apple-framework leaks with no Flow frame in their stack.
3. **Objects that outlive their session:** after `--reopen N`, there have been N+1 sessions. A per-session type (look at `PlayerSession`, `MediaPipeline`, decoders, workers, rings) should still count 1. A count of N+1 means every old session was kept. If `leaks` missed it, the objects are still reachable: find the holder with step 5.
4. **Steady-state growth:** objects in the `--diffFrom` output are suspects only if they keep growing. Re-record with a longer `--seconds` and check that the count scales with time. Pools and queues such as `FFmpegPacket` go up and down with queue depth.
5. **Churn and peak** (`--malloc-stacks full`): `malloc_history X -highWaterMark -allBySize | $Y` prints the peak with its largest stacks, plus cumulative `allocations:`. Δallocations ÷ Δ`Date/Time` between `A` and `B` gives allocations/s; divide by the fps to get allocations per frame.
6. **Before vs after:** compare `footprint` totals, per-type counts, and allocations/s under the same `--seconds` and `--reopen`. Memgraphs stay valid after Flow quits; symbolicate them with the same build.

## 6. Usage

`scripts/usage.py` samples the running app every second without attaching. It answers how much playback costs, and in which process; sections 2–5 answer where.

```sh
U=.agents/skills/profile/scripts/usage.py
$U record --seconds 15 --warmup 3   # summary; samples in tmp/usage/latest.jsonl (--json for JSON)
$U summary A.jsonl B.jsonl          # before vs after
$U watch                            # live table for a person
```

- It measures `--process` (default `Flow`), the helpers it is responsible for (`VTDecoderXPCService`), and `--include` (default `WindowServer`).
- Playback stats (fps, drops, GPU ms per frame) need `"mcp.enabled": true` in `~/.config/flow/settings.json`.
- **Check `Notes` first.** They flag runs that are not steady playback (paused, low fps, drops, throttling, battery). Fix and re-record.
- **Compare the total.** Decoding runs in `VTDecoderXPCService` and compositing in `WindowServer`, which also covers every other window on screen.
- **Compare work, not percentages:** instructions/s, energy, GPU ms per frame. Record at least two runs per side under the same window, display, and power state.
