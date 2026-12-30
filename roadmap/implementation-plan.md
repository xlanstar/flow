# Implementation plan

> What is left to do on `main`, the known issues, and pending design. Read [`AGENTS.md`](../AGENTS.md), [`docs/architecture.md`](../docs/architecture.md), and [`docs/requirements.md`](../docs/requirements.md) first.

## Strategy

- Correct architecture and design come first and are never traded away. Performance work waits.
- When an architecture or design turns out to be wrong, fix it before extending features. Such fixes go ahead of the feature they affect in the next steps, each with tests. Data plane abstractions use generics and `InlineArray`, not existentials.
- Extend and abstract the core step by step, keeping it fast and light.
- Benchmarks keep every step from getting slower; do not optimize beyond that. Costs are of two kinds (see [Abstraction tax](../docs/benchmark.md#abstraction-tax)):
  - **Abstraction tax** (gated): refactoring or abstraction that adds no feature. The Minimal scenario keeps its pass count, copies, and hot path allocations, with at most +2% instructions per frame, +50 KB binary size, and no new dylib loaded at launch that AppKit does not load.
  - **Feature cost** (recorded and reviewed, no 50 KB limit): the code and libraries a feature itself needs. The feature's commit records the increase and what was already trimmed; after review the size baseline is recorded again. Options to trim more are in [Feature cost](#feature-cost). Existing scenarios that do not use the feature still pay no more than the abstraction tax. Before a release, review the change in `totalBytes` since the previous one.
- `FlowAudioToolbox` comes late.

---

## Next steps (suggested order)

1. **Deferred**
   - Launch history: `launch --record` needs `sudo purge` for `cold`, so it must run in a terminal. `History/Launch/` has no record since before v0.1.0. Run `scripts/bench.sh launch --record` and commit `History/Launch/` on its own.
2. **Extend step by step**, each item with a scenario and a plan golden, within the abstraction tax
   - **Formats** (PLAY-04 is done; add these when needed)
     - Alpha layouts (HEVC with alpha, ProRes 4444): waiting for the product decision on the background (see [Frame layouts](architecture.md#built-in-steps)). Until then alpha is dropped and the picture is opaque.
     - 12-bit H.264: libavcodec decodes it to existing 12-bit layouts, but Homebrew's x264 is 8 and 10-bit only, so there is no reproducible sample and `FFmpegVideoDecoder` returns `.none`. With a sample source, enable it and add a FormatMatrix case.
     - Theora (Ogg): rare, and needs the chroma format from the identification header. Homebrew's ffmpeg has no libtheora encoder, so `scripts/make-fixtures.sh` cannot make a sample; wait for a reproducible source.
   - **Passthrough** (PLAY-16): only hardware verification is left (see [To verify on hardware](#to-verify-on-hardware)). When it passes, check off PLAY-16, add the switch to the Settings window, and drop "experimental" in `CHANGELOG.md`.
   - **External modules** (MOD-01; design in [External modules](architecture.md#external-modules)), in order, each with tests
     1. **Remaining capabilities**: audio output, subtitle renderer, UI (`NSView *`), and `player` with JSON and events.
     2. **Display** (`x-` capabilities): presenter, display and image runtime (`FlowPlan`, `display.step.*`, `runtime_interface`), and frame runtime. Verify with goldens drawn by a test module's runtime and presenter; Micro measures the frame runtime's continuation per frame.
     3. **Freeze ABI 1**, with SDK 1.0.0 in every language. First:
        - Integer constants are untyped `#define`s, so each binding must map them to the type of the field they fill (`FLOW_CHROMA_*` is `uint8_t`, `FLOW_TRACK_*` is `int32_t`).
        - `passthrough_format`'s `output->passthrough` must stay valid until `destroy`, which forces SDKs to keep a copy per name.
        - Complete `AudioFormat` (see [Core interfaces and pending design](#core-interfaces-and-pending-design)).
        - Add constants for the layouts added since ABI 0: `gbrp`, `gbrp10`, `gbrp12`, the 12-bit planar ones, `p216`, `p416`, `gray10le`, `gray12le`.
        - Add field order and the time grid (`FlowVideoFormat.field_order` and `time_grid`, and a frame's field order and repeated fields). In ABI 0, external decoders' frames are progressive and external demuxers have no `timeGrid`.
        - Drop the `x-` prefix from what has settled.
        - Measure `scripts/bench.sh launch` with N installed modules; load lazily if it exceeds the PERF-02 budget.
   - **Official modules** ([`xlanstar/flow-modules`](https://github.com/xlanstar/flow-modules); SDK problems found there go to the ABI 1 list above)
     - [Mark official modules](architecture.md#official-modules) on the Modules page and the website.
     - Measure ArtCNN on other chips. On the M4 Max, 1080p to 2160p takes 2.8 ms per frame with C4F16 and 11.5 ms with C4F32.
     - **Frame interpolation** (AI-04): a prototype (DistilDRBA v2_lite, Metal kernels, half precision) shows it can run in real time. On the M4 Max one 1080p frame takes 2.0 ms, so 24 to 60 fps uses about 10% of the GPU at full clock, and 109 to 148 MB. Extrapolated by compute power, an M4 would use about 40% and an M1 about 61%. Compared with dropped original frames, its quality is below RIFE 4.22 lite (extrapolated to about 38%) in 8 of 10 scenes.
       1. Port RIFE 4.22 lite to the same kernels, compare both by eye during playback, and choose one.
       2. Design [time windows and frame rate changes](architecture.md#metal) and the [output frame rate](architecture.md#time), and open them to the SDK once the core and `FlowMetal` support them.
       3. Prefer keeping the algorithm and model in `flow-modules`; build them in only if AI-04 has to work without installing anything.

       Not used: the original DRBA and GMFSS, whose softsplat is licensed for academic use only, and Apple's `VTLowLatencyFrameInterpolation`, whose factors of 2 and 4 cannot give an even 60 fps.
   - **Network sources** (see also [HLS](architecture.md#ffmpeg) and [accounts](architecture.md#platform-integration))
     - Demux cache in `PacketSource` (see [State machine and seeking](architecture.md#state-machine-and-seeking)). Today only `HTTPSource`'s 16 MiB, `SMBSource`'s 3 blocks, and the packet rings are read ahead, and going back past what is kept requests it again.
     - Seeking in ADTS `.aac` reads forward from the last recorded frame, which takes long for a far target over a network. Estimate the position from the bit rate, then read forward to correct it.
   - **Frame Graph and user shaders**
     - Metal 4 Frame Graph nodes: [time windows and frame rate changes](architecture.md#metal), with the first GPU node that needs neighboring frames (such as AI-02). When a node ships, add a playback scenario with a Metal segment to compare with `play-1080p24-h264-frame-node`.
     - [Frame Graph](architecture.md#frame-graph): keep instances across parameter changes, with the first node type that need not evaluate again; limit a GPU segment's work, measured with the first expensive Metal node that ships (AI-02).
     - [VapourSynth](architecture.md#vapoursynth): float output, a QTGMC preset node, and the seek cost of heavy scripts, measured on a machine with QTGMC's dependencies.
     - `//!BUFFER` in `.metal` user shaders: layout rules to be decided (see [GLSL and user shaders](architecture.md#glsl-and-user-shaders)).
     - Deinterlacing and inverse telecine nodes (VID-10). Field order and soft telecine are already known (see [Core protocols](../docs/architecture/engine.md#core-protocols)). Then:
       - Play soft telecine in film time. It now shows 3:2 on the field grid (`timeGrid`, 59.94 Hz); with evenly spaced 24000/1001 PTS and no `timeGrid`, every frame lasts equally long at 24 and 120 Hz. This needs a time axis in `FlowModuleAPI` shared by `FlowFFmpeg` and `FlowVideoToolbox`, and re-anchoring in mixed content such as 29.97i ads. Matroska, whose index lists only keyframes, and HLS are not detected yet.
       - HEVC that codes fields as pictures (`field_seq_flag`) decodes each field to a half-height picture, for a node to pair. No sample, not verified.
   - **AI-01 to AI-03, VID-07**: can start, as the Frame Graph is ready. ArtCNN already gives real-time super resolution, so whether to add a larger Core ML model for AI-01 is open. The [Governor](architecture.md#governor) (AI-03) decides from the timing of segments and Display nodes.
3. **Compositing cost** (measured as in [Compositing](../docs/benchmark.md#compositing); why not AVPlayer or `AVSampleBufferDisplayLayer`: [Presenter](architecture.md#presenter)). In a window, `WindowServer` composites every frame of `MetalLayerPresenter` on the GPU (M4 Max, 1280x720 pt: about 1.75% for 1080p24, 4.5% for 4K HDR10 60p), while the display hardware composites QuickTime Player directly at almost no cost. Test each idea A/B with the probe. Adopt it only if `WindowServer` GPU, GPU energy, and DRAM bandwidth fall without losing pass count, pacing, or quality. This does not block step 2.
   - **Probe**: add variants of the `CAMetalLayer` drawable's format, writing method, and size to `Compositing`. Read GPU energy (`Energy Model`) and the GPU's DRAM bandwidth (`AGX` in `PMP` / `DCS BW`) through IOReport, which needs no root; other hardware's bandwidth does.
   - **Fullscreen**: check whether direct compositing continues while the control bar or an OSD shows.
   - **Losslessly compressed drawable**: write the last pass with a render pass into a `framebufferOnly` drawable, which keeps the compression a compute write loses (see [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)). Measure `WindowServer`'s reads and the GPU, and weigh them against the GPU context memory behind [ADR 17](../docs/architecture.md#decisions).
   - **Y'CbCr IOSurface in `CALayer.contents`**: check with the probe that it is composited directly, HDR included. If so, consider having the Display Graph write it instead of a drawable.
   - **Smaller composited area**: a layer that covers only the video, leaving the black bars to the background; in windows larger than the source, compare rendering at source resolution and scaling in the compositor.
   - **Window structure**: the extra cost of FlowMac's SwiftUI window (`AppKitWindowHostingView`), title bar, and overlays, which prevented direct compositing in a window in the probe's study.
   - **SDR color spaces without a name**: BT.470M (gamma 2.2) and DCI-P3 (another white point) are tagged approximately as SMPTE C and Display P3 (see [Output color](../docs/architecture/rendering.md#output-color)). In FormatMatrix, `bt470m` red has ΔE 11.3 and `dci-p3` 100% gray ΔE 12.4, marked `approximated`. A `CGColorSpace` built from their primaries, white point, and curve would let ColorSync convert exactly; adopt it only if `WindowServer` GPU and direct compositing are unaffected.
   - **Graph tone mapping's drawable**: with headroom above 1 it is `rgba16Float` extended linear Display P3, 8 bytes per pixel and 4 or 5 drawables, about 309 MB in fullscreen on a 16-inch MacBook Pro. `rgb10a2Unorm` with PQ and `toneMapMode` `never` (the compositor shows values as they are) would halve drawable memory, writes, and `WindowServer`'s reads. Do it with the [brightness baseline](architecture.md#built-in-steps) calibration, and check in `WindowServer` GPU that it avoids the slow 10-bit path.

---

## Known issues

### Correctness

- **The first drawable after vsync resumes reports `presentedTime` 0**: after the display link pauses and resumes, as when seeking while paused, the first drawable reaches the screen (confirmed by screen capture) but its presented handler reports 0. `Present`, `framesPresented`, and the latency estimate miss it, as with a new layer's first two drawables (see [Threads and components](../docs/architecture/rendering.md#threads-and-components)). Open: present a redrawn frame first when resuming, or count without the handler.
- **Graph tone mapping drops frames in fullscreen**: with `render.tonemap=bt2390` in fullscreen on the built-in 120 Hz display, `bench-2160p60-hevc10-hdr10.mp4` steadily loses a third of its frames (about 40 fps), at 278 µs GPU time and 0 late frames; the code shows no cause. A window does not drop, though it may have been on an external 60 Hz display.
  - Reproduce: turn on `mcp.enabled`, open the file, and set `render.tonemap` to `"bt2390"` and `window.fullscreen` to `true` through MCP. After 4 s, read `statistics` twice, 10 s apart. Compare the per-second change of `framesRendered`, `framesDropped`, `framesPresented`, `display.framesSubmitted`, and `display.framesSkipped`, and look at `display.maxInFlight` and `presentationLatency`. Controls: a window on the built-in display, and fullscreen with `render.tonemap=system`.
  - Hypotheses: the display link calls back only about 40 times a second (`framesRendered` about 40/s, `display.framesSkipped` flat); no drawable or slot is free, so about 20 `render` calls return `deferred` (`display.framesSkipped` about 20/s); `WindowServer` takes longer than a refresh to composite the fullscreen `rgba16Float` layer and drops or merges drawables (`display.framesSubmitted` about 60/s, `framesPresented` about 40/s).
  - Investigate together with Graph tone mapping's drawable in [Next steps](#next-steps-suggested-order).
- **Downmixing differs by codec** (PLAY-14): libswresample does not normalize the downmix matrix for Float32 output, and the core limits the peaks above full scale (see [Audio graph](../docs/architecture/audio.md#audio-graph)). One rule for all codecs is still to be chosen: `rematrix_maxval` of 1 (7.7 dB quieter), or downmixing in the decoder. For AC-3 the latter takes 4 instead of 13 allocations per packet and 31% fewer instructions, but is 7.4 dB quieter, uses the stream's own coefficients, and must reopen the decoder when the output channel count changes. Whether output devices really clip samples above 1.0 is not measured; some HAL paths apply software volume in floating point before converting to integers.
- **MP3 and ADTS `.aac` with an ID3v2 tag between 4 KiB and 1 MiB do not open**: `FFmpegDemuxerFactory.probe` reads only 4 KiB, and when libavformat cannot skip the tag its score is at most 24, below the threshold. An MP3 with cover art is enough (measured with a 64 KiB tag). Fix: when the tag is longer, read past it and probe again.
- **MPEG-TS clock jumps missed when opening**: a jump that sampling misses (see [FFmpeg](../docs/architecture/modules.md#ffmpeg)) is not counted in `Track.duration`, and seeking past it before reading it lands off by the jump. Bisection stops when its positions run out, after about 4 jumps in a large file. Neither the sampling limit nor multi-program streams have been checked with real broadcast recordings, for lack of samples. Options: let the contract update the duration after opening, or scan the whole file in the background.
- **A/V transition on a speed change**: A/V is off by about the rate difference times (output latency + wait for the next IO callback + time stretch transition). Below `hardResyncThreshold` (50 ms) the difference lasts several seconds; above it the clock jumps, so the picture freezes when speeding up and skips when slowing down (hundreds of ms on Bluetooth). Derived from the code, not measured. Design: [Clock and A/V sync](architecture.md#clock-and-av-sync).
- **Pausing before the first audio is heard stops the clock early**: between starting and the first audible sample, the clock is early by up to one output latency (about 200 ms on Bluetooth). The reported position never precedes the start, but pausing then stops the clock before it. Design: [Clock and A/V sync](architecture.md#clock-and-av-sync).
- **Flaky tests on a loaded machine**: they pass alone. Find the root cause before relaxing an assertion; several earlier ones were real races or bugs.
  - `scripts/test.sh` over all packages, seen once each: `SubtitleTests.libassDrawsTheCues`, and five audio fallback tests of `PlayerSessionTests` failing together under heavy load. Two of these waited for `.playing` with a 1 s clip and now use 3 s; whether that was the cause is unconfirmed.
- **VapourSynth evaluation cannot be interrupted**: evaluation at load delays the first frame up to `frameGraphFirstFrameTimeout` (10 s). If `makeSegment` never returns, what it holds is never freed. libvsscript's `evaluateBuffer` holds a process-wide mutex throughout, which other evaluations' `setVariable` and `freeScript` in `retire` wait for (measured with VapourSynth 82). One evaluation that never returns therefore blocks loading, rebuilding, and freeing for every later media, and a queue per segment does not help. The real fix is to go back to an XPC helper (see [Risks](architecture.md#risks)).
- **Apple bugs to report** with Feedback Assistant:
  - **Shader validation captures pipelines late**: with `MTL_SHADER_VALIDATION=1`, `MTL4PipelineDataSetSerializer` receives a pipeline 7 to 11 ms after its synchronous compile returns, with no API to wait for it, so `serializeAsArchiveAndFlush` may write no archive. `cachesBySource` failed in 13 of 150 runs of all UserShaders tests, in 0 of 100 without validation, and in 0 of 150 alone; it is marked `withKnownIssue`. The product is unaffected, since `makeArchive` cannot load archives under validation anyway. Ruled out: compiling the same source concurrently, and releasing the capturing compiler early. Attach the measurements and steps.
  - **Shader validation keeps a freed heap**: with `MTL_SHADER_VALIDATION=1`, a reused `MTL4CommandBuffer` keeps an unretained reference to a freed heap, and committing it again accesses the freed object. Flow avoids this with new command buffers when the pass memory changes (see [DisplayRuntime](../docs/architecture/rendering.md#displayruntime)). The reproduction of about 40 lines is not in the repository and must be rewritten. An external node whose residency set contains a heap can hit the same bug when the pipeline changes but the pass memory stays. Confirm with a test node, then also replace the command buffer when the slot's `DisplayResources` change.
  - **Asynchronous Metal compilation crashes**: launched through LaunchServices, `MTL4Compiler`'s `completionHandler:` API reads a hash key on a stack that has returned and crashes in `MTLHashKey::getHashTools`. Flow uses the synchronous API instead. Attach the crash stack and the lldb finding: the address is on the stack of a worker that has returned, created by the AGX dispatch block for asynchronous pipelines. A minimal `.app` does not reproduce it, and the trigger is unknown. External modules that use that API can crash the same way.

### Performance and measurement

- **`Metal4DisplayPipeline.render.sampled` allocations vary**: the same build gives a p0 of 4 or 6 (6 runs each of `e812c35` and `d819c18`, same distribution). The gate allows no change, so `micro` often reports a false regression. Find the 2 extra allocations, or gate p50.
- **PERF-02 margin**: `warm` `firstFrame` has a p90 of about 286 ms against a budget of 300 (M4 Max), within about 10 ms of the time on screen measured with ScreenCaptureKit.
  - Median segments: dyld to `Activate` 76 ms; module activation until the video view enters the window about 120 ms, mostly AppKit and SwiftUI (main menu and window creation about 20 ms each); `History` 14 ms, of which the query is 1 ms and the rest is the window's first CA commit on the main actor; `Load` to the first `Render` 20 ms; `Render` to the screen 25 ms.
  - Does not help: opening the history store earlier; shortening only one of the HEVC session and the `AVAudioEngine` output, which start in parallel at 7 to 8 ms each. Not on the path: resizing the window before binding, creating the control bar later, preparing the Effects scalers.
- **Instructions per call since `279996b`**, up to `1cadc3e` in `History/`: `DisplayGraph.compile` 9839 to 10159, `DisplayProgram.uniforms` 240 to 246, `MockFrameSegment.next` 1516 to 1546, `FrameReorder.receive` 2726 to 2753, `RenderLoop.catchUp` 1497 to 1510, `SyntheticDecoder.decode.direct` 857 to 861.
  - `FrameFields.progressive` is a `static let` in another module, so `VideoFrame.init`'s default argument, `PictureParser.picture`, `VTVideoDecoder.decode`, `FrameSinkBridge.push`, and others call its addressor every time and save registers for it. Make it an `@inlinable` computed property, along with its `init`, and measure again.
  - `MockFrameSegment.next` also counts two atomics and locks three times per frame. Make the epoch atomic, count pulls only with `failsAtFrame`, and make `MockRootSource`'s position atomic.
  - `DisplayProgram.uniforms` itself compiles to the same instructions; the difference is in the benchmark's closure, unexplained.
- **`ended-1080p24-h264` sometimes shows high CPU**: some runs had a p50 of about 10% (0.06% when repeated), without a record of which metric; only `totalCPUPercentX100` has a budget. Not reproduced in 20 runs (100 workers) with the screen locked, at most 0.11%.
  - Most likely, another client's `VTDecoderXPCService`: the worker excludes instances running when it starts, but counts every one that starts later. Less likely: Flow's own instance working after draining, or a thread of Flow's outside the engine, whose threads are gated at 0.
  - Next time, look at `environment.vtDecoderInstances` and `environment.vtDecoder*StartMilliseconds`. Flow's instance starts 19 to 35 ms after the worker; more than one, or another start time, means another client.
  - Then count only instances whose responsible process (private API `responsibility_get_pid_responsible_for_pid`) is the worker's; for a command line tool that is the terminal app that started it. This also covers instances that restart.
- **Decoding at full speed while the window is covered**: Flow then uses no GPU and only takes due frames by the clock, but `VTDecoderXPCService` keeps decoding (about 82M instructions/s for 4K60 HDR). `kVTDecodeFrame_DoNotOutputFrame` does not help: reference frames are still decoded and the frame queue empties. Do it with `VideoDecoder.skip` (see [Core protocols](architecture.md#core-protocols)): skip non-reference frames while the display is stopped, so becoming visible needs no seek. Worth it only once `powermetrics` or battery drain shows hundreds of mW in the media engine.
- **The decoding session stays after `ended`**: the binding stays so the last frame remains and seeking works. For 4K HEVC 10-bit, the session adds about 144 MB to `VTDecoderXPCService`. Freeing only the session saves little, since `SurfaceTextureCache` still holds the pool's IOSurfaces; the most to gain is about 120 MB. Design: after a while in `ended`, the core stops video decoding, drops the decoder, and keeps only the current frame in the cache; `seek` or `play` rebuilds it through `replaceDecoder`, without a contract change. Deferred, as it is an optimization.
- **Scaler GPU cost**: ShaderBench on the M4 Max, median with the passes before it: 1080p to 4K takes 458 µs with Lanczos and 1000 µs with EWA Lanczos; 4K to 1080p takes 574 and 1506 µs. `display.nv12` at the same sizes takes 43 and 23 µs.
  - Specializing kernels by tap count gains nothing (within 2%). Merging fetches with hardware bilinear is worth keeping: point reads are 43% slower when upscaling and 114% when downscaling.
  - Upscaling is limited by fetches. About half of downscaling is the 4K pass before it; the rest is fetches and weights, 200 to 300 µs each and overlapping.
  - The option the data supports is a separable Lanczos: a horizontal pass, then the vertical one in the final sampler. Upscaling would fall from about 25 to 7.5 fetches per output pixel, an estimated 300 to 350 µs. Downscaling would not get faster without tabulated weights, and EWA is not separable. It costs one more pass, about 33 MB of heap for the `rgba16Float` texture in between with 4K output, and core support for a scaler's own horizontal pass.
  - Deferred, as it is an optimization. When doing it, check with `ab.py` that output differs by at most 1 code.
- **Redrawing only the overlay takes more GPU time than a whole frame** in the app (4K output, 3 passes and subtitles: p50 231 µs against 158 µs). The GPU's clock or caches are the cause, not the redraw, so nothing needs fixing: in ShaderBench at a steady load, redraws take 139 µs and whole frames 459 µs, and everything is 2 to 3.7 times slower when frames are sparse. To confirm, compare GPU clocks for static and animated ASS subtitles with `sudo powermetrics --samplers gpu_power -i 100`.

### To verify on hardware

- **Passthrough**: exclusive access and restoring were tested only against a fake HAL, plus taking and releasing hog mode and starting and stopping the IOProc on the built-in speakers. No device at hand lists non-mixable formats, so the Settings window leaves out `audio.passthrough`. `FlowAVAudio` reports a format change only when the sample rate or channel count changes, so switching to an HDMI device with the same format starts passthrough only at the next load or change of `audio.passthrough` or `playback.rate`.
  1. Connect an amplifier or TV that shows its input codec over HDMI and choose it in System Settings > Sound. Its format menu in Audio MIDI Setup must list formats such as AC-3 (encoded digital); otherwise use another receiver.
  2. Make `ac3-51.mp4`, `eac3-51.mkv`, `dts-51.mkv`, and `truehd-51.mkv` in `Benchmarks/Corpus/Generated/` with `scripts/make-fixtures.sh`. Set `"audio.passthrough": true` in `settings.json`, start Flow, and watch for `FlowCoreAudio`'s `claimed device` message with `log stream --predicate 'subsystem == "Flow"' --info`.
  3. Play each one: the receiver shows Dolby Digital, Dolby Digital Plus, DTS, or Dolby TrueHD, with the sine in the center channel. Unsupported formats must fall back to audible PCM. Note the physical format chosen for each (`'cac3'` or `'lpcm'`).
  4. Pausing, seeking, changing `playback.rate` (to PCM, and back to passthrough), and `audio.mute` (silence) all work; `audio.volume` has no effect.
  5. Restoring: after pausing and after quitting Flow, the format in Audio MIDI Setup is the original PCM and other apps can play. Unplugging HDMI or choosing the built-in speakers during playback continues there in PCM. Also end Flow with `kill -9` during playback and note whether the device stays in the AC-3 format; the system should release the exclusive access.
  6. Then finish PLAY-16 as in [Next steps](#next-steps-suggested-order) and record the result in [Passthrough](../docs/architecture/audio.md#passthrough).
- **Graph tone mapping**: the brightness of the compositor and Graph paths is not calibrated with ScreenCaptureKit HDR capture (see the brightness baseline in [Built-in steps](architecture.md#built-in-steps)); only offscreen output was compared with reference values. Not checked by eye: external displays without EDR, and `contentsHeadroom` following brightness changes.
- **SMB and WebDAV**: tested against loopback servers in unit tests, and through the engine against Samba 4.23 (guest and password) and Apache 2.4 `mod_dav` (Basic, Digest) in local Docker containers, wrong passwords and missing files included. Not tested on a NAS or Windows, or over Wi-Fi or VPN.
  1. Put `bench-2160p60-hevc10-hdr10.mp4` and `bench-1080p24-h264.ts` in a shared folder on a NAS (Synology, QNAP) and on Windows, and play them with `flow 'smb://user:pass@<host>/<share>/<file>'`: opening, seeking, and playing to the end, without frames dropped for I/O in the statistics OSD. Do so over Ethernet and Wi-Fi, and with `<host>.local`, the IP address, and `DOMAIN;user`.
  2. Shares that require signing or encryption (Windows `Set-SmbServerConfiguration -EncryptData $true`, Samba `server smb encrypt = required`) play. Domains that allow only Kerberos fail, as Kerberos is not included; note the message.
  3. Pause for 20 minutes or more and resume, and cut the network for a few seconds during playback: Flow reconnects and continues from the same place. If the network stays down, it shows an error after its timeouts and retries. The interface never blocks, and stopping returns at once.
  4. WebDAV: play and seek with `davs` and a password on a NAS and Nextcloud (`davs://.../remote.php/dav/files/<user>/...`). A server with a self-signed certificate must fail with the system's TLS error.
  5. Record results and differences, including hosts that do not resolve such as NetBIOS names, in [Network](../docs/architecture/modules.md#network), and remove this item once fixed.

### Feature cost

Options to trim the cost of features that shipped, as [Abstraction tax](../docs/benchmark.md#abstraction-tax) asks. What each one added is in its commit; trimming already applied everywhere is in [Optimization levels](../docs/architecture/packages.md#optimization-levels).

| Feature | Cost | Option |
| --- | --- | --- |
| Settings window | About 294 KB | Generate rows from `PropertyDescriptor`; share the scaling section between the Video page and the Adjustments panel; edit shortcuts inside their rows |
| libass | 1.82 MB | More `HB_LEAN` items, which change layout with variable fonts, vertical text, or anchors; `HB_MINI`, which breaks fonts that have only `morx` |
| Containers other than MP4 | FFmpeg +168 KB | Leave out ogg and Vorbis |
| Software video decoding | `libavcodec` +3.1 MB | Leave out what VideoToolbox covers: HEVC (the fallback when hardware fails, and for chips without RExt hardware) or H.264 (needed for High 10, 4:2:2, and 4:4:4) |
| Thumbnails | 108 KB | Remove the switch in the Settings window (about 4 KB) |
| Surround decoding | `libavcodec` +354 KB, DTS about 300 KB | Leave AC-3 and E-AC-3 to the system with `FlowAudioToolbox` (see [Technology](architecture.md#technology)) |
| dav1d | 712 KB | Build 8-bit only, about half; chips without AV1 hardware could then not play 10-bit AV1 |
| SMB and WebDAV | 318 KB and one dylib at launch (about 0.3 ms warm, M4 Max) | `dlopen` libsmb2 when the first `smb` URL opens: needs `dlsym` for the functions used and embedding it separately, as SwiftPM always links binary targets. Export only the symbols Flow uses: the tests' `LoopbackSMBServer` then needs another server |
| HLS | `libavformat` +68 KB | Leave out webvtt; multivariant playlists with subtitle renditions would then not open |
| Frame Graph and user shaders | About 4.2 MB (SPIRV-Cross 1.59, glslang 1.50) | Load the GLSL front end only when used, as a dynamic framework; keep only SPIRV-Cross's MSL back end |
| Storage in user shaders | A pass that uses storage waits for every earlier pass of the frame (not measured) | Nodes declare the storage they read and write, and passes wait only for those that share it |
| External modules | Symbols: `FlowExternal` 125 KB, `FlowModuleFormat` 59 KB | An `-Osize` target for the control plane (see [Layers](architecture.md#layers)) |
| Frame Graph read-ahead | Decoded surfaces 40.8 to 62.7 MB for 1080p24, 323.6 to 448.1 MB for 4K60 HDR10, when a segment passes its input through | Lower `EngineConfiguration.frameGraphPrereadSeconds` or `frameGraphPrereadBytes` |
| Metal 4 Frame Graph segment | 16 KB | Move `InvertFilterNode` and `InvertNode` to a target only tests and Benchmarks use |
| `display-resample` | Instructions per frame +11.6% for `play-1080p24-h264`, +8.6% with AC-3, +6.3% for `play-2160p60-hevc-hdr10` | Not tried: upsample by two with a half-band filter, then interpolate with a short one. Ruled out: skipping interpolation between phases, and fewer than about 30 taps, which both miss the current quality |

---

## Core interfaces and pending design

- Interfaces left out of Minimal on purpose, to add before the features that need them: `VideoFrame.dynamicHDR` and `VideoDecoder.skip` ([Core protocols](architecture.md#core-protocols)).
- `AudioFormat` lacks `bits_per_coded_sample` and the bit rate, which decoding ADPCM IMA WAV, WMA, and others needs. Add them with those codecs.
- `PlayerStatistics` should give a timestamp for each startup stage, since a process cannot read its own signposts.
- A playback mode without the clock, on a virtual `HostClock` driven by the presenter, for throughput benchmarks.
- **Drag preview**: bypass expensive Frame Graph segments while dragging the seek bar. Open: what counts as expensive (such as a segment that takes longer than a frame lasts), how the core knows about dragging (consecutive `.keyframe` seeks, or a Property), and whether the `.exact` seek on release waits for the segments to be rebuilt.
- **Keep the subtitle track when its capability returns**: see the intended track in [Subtitles](architecture.md#subtitles).
- **Per-file overrides**: `sub.delay` and `sub.track` cannot be saved, so Flow does not remember them per file, as mpv does. `PropertyDescriptor` has to tell "may be in the settings file" from "may be overridden per file".
- **Resuming**: MCP `load` could take a `start` parameter. A setting to turn resuming off (mpv `resume-playback=no`) and a limit on the size of the playback history come with the media library (LIB-02).
