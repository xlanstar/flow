# Architecture: not implemented

> Architecture designs that are not implemented and open decisions. Headings match the corresponding files in `docs/`; when a feature is done, move its section to `docs/` in the same commit and rewrite it as fact.

## Open decisions

### Whether MetalFX temporal upscaling is a Frame Graph node

Temporal upscaling (`MTLFXTemporalScaler`) is the only MetalFX effect that fits [ADR 17](../docs/architecture.md#decisions) and could be used on video (see [DisplayRuntime](#displayruntime)). It would be a Frame Graph node with a time window of one previous frame.

- **Missing inputs**:
  - Motion vectors: VideoToolbox does not output the decoder's, so Flow must compute optical flow (a kernel or Vision), which loads the GPU or ANE.
  - Depth: a constant.
  - Jitter: video frames have no subpixel jitter, the main source of temporally accumulated detail. Only stability and antialiasing may remain.
  - Scene cuts: must be detected to set `shouldResetHistory`.
- **Cost**: upscaling to the output size in the Frame Graph enlarges the read-ahead memory and recompiles with the display size. The Metal 4 version uses a machine learning encoder; whether that allocates another GPU context is not measured.
- **Decide by experiment**: adopt it only if it clearly beats the kernel scalers and Core ML super resolution (AI-01).

---

## Technology

What exists: [`docs/architecture.md`](../docs/architecture.md#technology).

| Layer | Choice | Module | Reason |
| --- | --- | --- | --- |
| Containers | More demuxers, such as MPEG-PS, and streaming protocols | `FlowFFmpeg` | Cover almost every container and protocol |
| Audio decoding | AudioToolbox (AC-3, E-AC-3, and others decoded by the system) | `FlowAudioToolbox` | Leave patent-encumbered formats to the system |
| Audio output | Multichannel and spatial audio | `FlowAVAudio` | AirPods spatial audio |
| Subtitles | Bitmap subtitles decoded to RGBA by `libavcodec` | `FlowFFmpeg` | Same decoding path as text subtitles |
| Dolby Vision | libdovi (RPU parsing) and Flow's own Metal reshaping and tone mapping | `FlowDolbyVision` | Hardware decoding yields only the base layer; Flow must apply the RPU |
| Neural networks | Core ML (ANE first, GPU as fallback) on IOSurface-backed `CVPixelBuffer`s | `FlowCoreML` | The ANE saves power and leaves the GPU free; zero-copy |

---

## System overview

What exists: [`docs/architecture.md`](../docs/architecture.md#system-overview).

### Structure

New parts join the existing structure without changing its dependencies:

```mermaid
flowchart LR
    Library[Media library] --> PAPI[[FlowPlayerAPI]]
    Intents[App Intents] --> PAPI
    PAPI -.->|implemented by| Kernel[Kernel]
    Kernel --> API[[FlowModuleAPI]]
    DV[FlowDolbyVision<br/>nodes] -.->|implements| API
    ML[FlowCoreML<br/>FrameRuntime and nodes] -.->|implements| API
    AT[FlowAudioToolbox<br/>AudioDecoder] -.->|implements| API
    Bitmap[FlowFFmpeg<br/>bitmap subtitles] -.->|implements| API
```

---

## Packages

What exists: [`docs/architecture/packages.md`](../docs/architecture/packages.md).

### Directories

New modules, and additions to existing packages:

```
Flow/
├── Packages/
│   ├── Core/Sources/Kernel/FlowEngine/   # + Governor
│   ├── Library/                          # + media library
│   └── UI/                               # + OSD feedback for user actions
├── Modules/
│   ├── AudioToolbox/                     # AudioToolbox AudioDecoder
│   ├── CoreML/                           # CoreMLRuntime, super resolution and denoising nodes
│   ├── DolbyVision/                      # RPU parsing with libdovi, reshaping node (depends on Metal)
│   ├── Effects/                          # + deband, deinterlace, dynamic tone mapping
│   ├── FFmpeg/                           # + bitmap subtitle decoding and rendering
│   └── Metal/                            # + fallback nodes
└── Vendor/
    └── libdovi.xcframework
```

### Layers

- **`FlowExternal`**: split the control plane (JSON conversion, installation, recovery) into an `-Osize` target; the data plane adapters stay `-O`.

---

## Playback engine

What exists: [`docs/architecture/engine.md`](../docs/architecture/engine.md).

### Core protocols

```swift
public protocol VideoDecoder: AnyObject {
    // Set by FlowEngine on the Video decode thread when playback falls behind; decoders may ignore it
    var skip: DecodeSkip { get set }   // .none / .nonReference
}

public struct VideoFrame: @unchecked Sendable {
    // Per-frame dynamic metadata; static metadata is in VideoFormat.hdr
    public let dynamicHDR: DynamicHDRMetadata?   // Dolby Vision RPU, HDR10+ (VID-07)
}
```

- **Geometry**: the Display Graph applies `VideoFrame.geometry` to each frame, instead of compiling the track's geometry into the plan, so it can change within a stream.
- **`configure`**: components that can be reconfigured get a `configure` method on the control plane. `FlowEngine` calls it while the component is paused, never during processing.

### Clock and A/V sync

What exists: [Clock and A/V sync](../docs/architecture/engine.md#clock-and-av-sync).

- **Refresh rate** (VID-12): in fullscreen, request a display refresh rate that matches the video. Only the output frame rate decides it, and nodes whose output depends on the refresh rate read the display's capability (see [Time](#time)), so the two never chase each other.
- **Aligned start**: when `display-resample` locks, A/V can be off by up to half a callback interval (about ±20.8 ms with a 24 Hz callback), and the clock's slew of at most 0.05% takes about 40 s to remove it. Instead, on start, seek, and resume, trim or pad up to half a frame of audio on the refresh grid, so frame boundaries fall on callbacks and the lock starts near 0.
- **Clock transition on a speed change**: the clock changes rate at once, but audio already handed out still plays at the old rate for the output latency, the wait for the next IO callback, and the roughly 2048 frames inside the time stretch (see [Playback speed](../docs/architecture/audio.md#playback-speed)). A/V is off by the rate difference times that sum: below `hardResyncThreshold` (50 ms) it is slewed by at most 0.5% over several seconds, above it the clock jumps by the whole error (hundreds of ms on Bluetooth). Derived from the code, not measured. Design:
  - `AudioTimestamp` reports the rate at which the pulled frames are heard, and the clock changes rate at the host time they are heard.
  - `setRate` then no longer re-anchors, but while playing it must still write the clock (such as the same anchor) to advance its version. Otherwise a start that read the old rate would write the old rate again.
  - Audio start has the same problem: the clock is anchored to the future time the first sample is heard and extrapolated back, so pausing meanwhile stops before the start point. Hold the clock at the start point until that host time instead.
- **`audio.delay`** changes only the audio time mapping. Subtitles are chosen by the media time each draw shows, the same time that selects the frame, so dropped frames do not desynchronize them.

**Falling behind**: degrade in order, with hysteresis, and show each step in the statistics OSD.

- **Without a Frame Graph**: lower node quality levels (see [Governor](#governor)), then skip non-reference frames in the decoder (`VideoDecoder.skip`, driven by the `videoLag` the Render thread publishes), then drop frames at display.
- **With a Frame Graph**: lower node quality levels, then bypass the slowest segment, then drop frames at display. Segments may read neighboring frames, so a missing input frame would corrupt their output: never drop or skip frames before the Frame Graph.

### State machine and seeking

- **Demux cache**: the core keeps a forward cache (bounded by seconds and bytes) and a backward cache in `PacketSource`, so short backward seeks do not read the network again.

### Presenter

What exists: [Presenter](../docs/architecture/engine.md#presenter) and [Output color](../docs/architecture/rendering.md#output-color).

- **`preferredDynamicRange`**: test whether the macOS 26 replacement for `CALayer.wantsExtendedDynamicRangeContent` works for Flow.
- **Compositor peak**: the compositor maps by the mastering peak only, so a video whose MaxCLL is far below it (4000 nits mastering, MaxCLL 1000) is darkened more than needed. To decide: whether the drawable's mastering peak becomes `sourcePeak` (MaxCLL first), including color adjustments. When the user brightens the picture the compositor would then darken it and cancel part of the adjustment, so compare on real displays.
- **`AVSampleBufferDisplayLayer` is not used**, and picture in picture is dropped with it. Given Y'CbCr, `WindowServer` does not composite it on the GPU (M4 Max, 1280x720 pt: 1.75% to 0.05% for 1080p24, 4.53% to 0.06% for 4K HDR10 60p) and the work does not move to other hardware. But it saves only a fixed compositing cost per frame, and does not fit the general case:
  - It has no directly composited format above 10 bits or with alpha. R'G'B' must become Y'CbCr (`x444` is worth about 9-bit R'G'B'), with overlays composited first.
  - Glass controls and FlowMac's SwiftUI window (`AppKitWindowHostingView` as content) send it back to GPU compositing.
  - It gives no per-frame presentation time for pacing and latency statistics.

  `MetalLayerPresenter` stays. Method: [Compositing](../docs/benchmark.md#compositing).

---

## Rendering

What exists: [`docs/architecture/rendering.md`](../docs/architecture/rendering.md).

### Frame Graph

What exists: [Frame Graph](../docs/architecture/rendering.md#frame-graph).

- **Parameter changes**: a changed parameter rebuilds the segment. `NodeType.update` keeps an instance today only in the Display Graph. When the first Frame Graph type can change parameters without evaluating again (VapourSynth and SVP parameters are scripts, so they cannot), compiling calls `update` instead of `make` for an entry with the same index and type. `true` then also promises an unchanged descriptor, `SegmentRequirements`, and output spec: the chain stays, a new generation starts at the playback position, and the segment reads the new parameters in `reset()`.
- **Format**: segments keep exchanging native YUV (one 4K `rgba16Float` frame is about 66 MB, which rules out reading ahead). A node may declare that it needs linear RGB; the runtime that reads it converts.
- **Display information**: the framework never recompiles the Frame Graph for a display change. A node whose output depends on the display subscribes to a read-only Property and changes its own settings, which recompiles as usual.
- **Too little read-ahead**: at high output frame rates, when the memory limit leaves less than about 0.2 s, degrade (see [Governor](#governor)) instead of reading less. The only floor today is `videoFrameHighWater`.
- **GPU contention**: Metal segments share the GPU with the display pass, and one long command buffer delays it until frames drop. Do this with the first expensive Metal node that ships (such as AI-02): `Metal4FrameSegment` reads each frame's GPU time from the commit feedback, and above a limit splits later frames into several command buffers between nodes, so the display pass can run in between. A single node above the limit cannot be split. Set the limit after measuring the display pass delay with that node and ShaderBench.

### Time

- **Edges**: at a keyframe seek's start and at the end of the file, runtimes with a time window repeat the edge frame for missing neighbors.
- **Output frame rate from the refresh rate** (design with AI-04): a frame interpolation node picks its output rate from the candidates `FlowEngine` offers, `highest refresh rate / (k * rate)` for positive integers k. That keeps `display-resample` possible and avoids chasing the refresh rate.

### Node types and parameters

What exists: [Node types and parameters](../docs/architecture/rendering.md#node-types-and-parameters).

- **Replacing an imported file**: importing over or editing a VapourSynth script does not rebuild the segment that uses it (see [VapourSynth](../docs/architecture/modules.md#vapoursynth)). Rebuilding needs two things: a source version in the node's identity (`FramePlan.Node` compares only entry, parameters, and descriptor), and a recompile when a file's content changes (`nodeFilesChanged` only updates `render.node-types`, which is unchanged when the names are).

### Node editing

What exists: the lists in the [Settings window](../docs/settings.md#settings-window) ([ADR 27](../docs/architecture.md#decisions)).

- **Processing page redesign**: Preprocessing, Postprocessing, and Pipeline are three sections. Required:
  - One view of both lists' instances in execution order (graph, hook, list position), marking the graph, and the hook even when nothing plays (a type does not know its hook before it makes nodes).
  - Links to the choices for the exclusive hooks (scaler, tone mapping, dither).
  - User shader import in the + menu, in the group of the module that offers it.
  - A way for a module to say whether a node is skipped because it is not needed or because it failed. Today an error thrown by `configure` always counts as a failure, and the page can only check whether another node of the entry runs.
- **Later**: bypass switches in the control panel, a graphical pipeline, and presets of combinations (like mpv profiles). Reconsider a graph editor, with the list as its reduced view, when the contract supports nodes with several inputs (comparison, split screen, masks).

### Display Graph

#### Runtime interface

What exists: [Runtime interface](../docs/architecture/rendering.md#runtime-interface).

- **Pointwise nodes**: nodes whose output pixel depends only on the same input pixel (`NodeDescriptor.isPointwise`) join the adjacent steps' pass instead of taking a pass of their own; see [DisplayRuntime](#displayruntime).
- **Conversion**: when a node's declared color space or format differs from its hook's, `FlowGraph` decides where to convert and the runtime provides the conversion node. Today such a node is skipped.

#### Built-in steps

What exists: [Built-in steps](../docs/architecture/rendering.md#built-in-steps).

- **Replaceable steps**: built-in steps become required slots with default nodes from the `DisplayRuntime`, which modules may replace, such as `FlowDolbyVision` replacing YUV to RGB to reshape when there is an RPU.
- **`render.tonemap` = `auto`**: use a module when the video has dynamic metadata (HDR10+, Dolby Vision) and a module supports it.
- **Degrading tone mapping**: the Governor degrades only within a path (such as dynamic to static) and never switches between the compositor and the Graph during playback.
- **Aspect ratio**: Property `video.aspect` overrides the video's aspect ratio.
- **Matrices**: support BT.2020 CL, SMPTE 240M, YCgCo, ICtCp, and the rest fully instead of approximating them.
- **Brightness baseline**: calibrate the compositor path (`CAEDRMetadata`) against Graph tone mapping, where 1.0 is 203 nits (BT.2408). Capture the same PQ gray through both paths with ScreenCaptureKit HDR and adjust one side if they differ.

**Frame layouts**: `VideoPixelFormat` grows to cover every plane layout, described by its existing properties. Add a layout only when something produces it, with a plan golden and an end-to-end test.

| Layout | CoreVideo | Produced by | Display |
| --- | --- | --- | --- |
| Packed | `y416`, `v210`, `2vuy` | VideoToolbox ProRes 4444 with alpha | `y416` is one `rgba16Unorm` texture; `v210` must be unpacked in the shader |
| Packed RGB | `BGRA`, `b64a` | PNG, QTRLE | As planar GBR: `yuvToRGB` with identity, applying only range and bit depth |
| Alpha | `v0a8`, `y416`, `s4as` | VideoToolbox HEVC with alpha, ProRes 4444 | The background (black, checkerboard, or a transparent window) is an open product decision; until then alpha is dropped and the picture is opaque |

- **Shader specialization**: new plane layouts add values to `FLOW_FC_PLANES` and change the Shader ABI. Alignment only changes the code scale uniform. As combinations grow, `Metal4Context.prewarm` builds only common ones and compiles the rest on first use.
- **Negotiation**: decoders can pick a layout once it is in `acceptedPixelFormats` (see [Decoding](../docs/architecture/engine.md#decoding)).

#### Hook points

What exists: [Hook points](../docs/architecture/rendering.md#hook-points) and [Texture table](../docs/architecture/rendering.md#texture-table).

- **RGB sources**: nodes at `plane(rgb)` read the merged R'G'B' and, as in mpv, run only for RGB sources. Today they are skipped, like the `plane`, `plane-scaled`, and `native` nodes of an RGB source.
- **Scaler per direction**: `render.scale` serves both directions. mpv also has `dscale` (hermite by default, which does not ring when downscaling); add `render.dscale` if needed.
- **Coordinates**: add rotation (mpv `NAME_rot`) to `TextureTransform`, for Display nodes that rotate before `scale`.
- **Film grain**: VideoToolbox or dav1d (on the CPU) applies AV1 film grain. To apply it with a node at `scaled`, `VideoFrame` must carry the grain parameters and the decoder must stop applying it.

#### DisplayRuntime

What exists: [DisplayRuntime](../docs/architecture/rendering.md#displayruntime).

1. **Merged passes**: `Metal4PointwiseNode` functions are linked into `flow_display` like samplers (static linking and `specializedName`), with one call site per hook (`flow_<hook>`, switched by a function constant). A pass splits only for a second node at the same hook, or when the kernel's fixed step order does not fit (such as `linearize` after `scaled` when tone mapping from the gamma light). Combinations compile in the background, and the unmerged plan runs until they are ready. Metal segments in the Frame Graph follow the same rule.
2. **Compute only**: replacements for what only render passes offer:
   - mpv fragment hooks become kernels. Quad shuffles emulate derivatives such as `dFdx`; sampling with an implicit LOD becomes `level(0)`.
   - MetalFX is not used; kernels scale (encoder kinds measured on macOS 27):
     - Spatial upscaling (`MTLFXSpatialScaler`) uses a render pass inside and cannot join a pass.
     - Temporal upscaling (`MTLFXTemporalScaler`) and temporal denoised upscaling (`MTLFXTemporalDenoisedScaler`) use only compute, the Metal 4 temporal version also a machine learning encoder. They need the depth and motion vectors of a renderer, which video lacks; see [Open decisions](#whether-metalfx-temporal-upscaling-is-a-frame-graph-node) for optical flow instead.
     - Frame interpolation (`MTLFXFrameInterpolator`) also needs depth and motion vectors, and mixes render and compute.
3. **Pipeline cache**: keep built-in pipelines across launches in an `MTL4Archive`. The first frame does not wait for optional nodes: bypass them until their pipelines are ready.

### Governor

Lowers node quality levels to fit a processing budget, so expensive nodes (neural super resolution, high-end scalers) lose quality before they are bypassed (AI-03). `FlowEngine` decides; `FlowGraph` applies it through the runtime.

- **Quality levels**: a node declares how many it has in its `NodeDescriptor` (such as model sizes or scaler kernels); one if undeclared. All levels output the same `NodeSpec`, so switching neither recompiles, starts a generation, nor drops frames already read ahead.
- **Budget**:
  - GPU: the GPU time of all passes in both graphs is at most the Property `render.gpu-budget` (default 0.8) of the elapsed time. A merged pass counts as one measurement.
  - Frame Graph: a read-ahead level that keeps falling counts as over budget. That covers runtimes that do not use the GPU, such as CPU and ANE.
  - `ProcessInfo.thermalState` at `.serious`, or Low Power Mode, lowers the budget.
- **Decision**: over budget, lower the recently slowest node that can still go lower by one level. Under budget for a while, raise levels one at a time; if raising goes over at once, lock that level for a while, so levels do not flip back and forth.
- **Falling behind**: this is the first step of [degrading](#clock-and-av-sync). The next steps start only when every node is at its lowest level.
- **Control**: Property `render.governor` (`auto` or `off`). The statistics OSD shows each node's level.

---

## Modules

What exists: [`docs/architecture/modules.md`](../docs/architecture/modules.md).

### Module model

#### External modules

What exists: [External modules](../docs/architecture/modules.md#external-modules).

##### ABI

- **Versions**: from the frozen ABI 1 on, keep adapters for N and N-1.
- **Data**: the data plane (overlay, vsync, `DisplayTarget`, `DisplayCounters`) uses structs and does not allocate. The control plane (Commands, `DisplayPlan`, and `player`'s get, set, observe, and events) uses UTF-8 JSON ([ADR 30](../docs/architecture.md#decisions)). JSON only gains keys, readers ignore unknown ones, and a capability marks a change of meaning. `FlowExternal` maps it by hand with `JSONSerialization`; `FlowModuleAPI` does not adopt `Codable`, for size.
- **Threads**: `async` methods (`preparePipeline`, `FrameSource.next`) become completions, called exactly once on any thread; the adapter bridges them with a continuation.
- **Two-step open**: add `connect` to `FlowMediaSource`, like `MediaSource.connect()` (see [Interruption](../docs/architecture/engine.md#interruption)). ABI 0 sources connect inside `open`, which cannot be canceled.
- **Coverage**: subtitle renderer, audio output, presenter, display, image, and frame runtime; Commands, key bindings, `player`, UI (`NSView *`, handed to `register(_:name:title:nsView:)`), and counters. Presenter, display, and frame runtime start as `x-` capabilities.

##### Nodes

- **Time window and frame rate changes**: `FlowMetal4FilterNode` takes one frame and gives one. Offer more in a new capability once the [Metal](#metal) nodes support it; frame interpolation can be an external module only then.
- **Quality of Frame Graph nodes**: `FlowFrameNode` has no `set_quality`, and Flow never calls `setQuality`. Add it with `quality_levels` in a new capability when needed.

##### Display

- **Pairing**: `metal4` accepts only `FlowMetal`'s presenters (`MetalPresenter` is internal). An external runtime accepts only presenters registered through the C ABI, usually from the same module; `accepts` gets the presenter's handle and id, the handle `NULL` for built-in ones. If external presenters need the built-in runtime, `FlowMetal` must open `MetalPresenter`, as the capability `presenter.metal4-destination`.
- **Plan**: the host numbers each `DisplayPlan` and encodes its JSON once (`FlowPlan`: `id`, `json`). `makePipeline`, `isPipelinePrepared`, `preparePipeline`, `ImageRenderer.render`, and `Presenter.apply` pass the `FlowPlan`; `passTimes(for:)` passes only the `id`, which runtimes use as a cache key.
- **Built-in steps**: an external runtime declares the steps it implements as `display.step.*` capabilities, which the adapter turns into `DisplayRuntime.supportedSteps`, so a new step in Flow does not raise the ABI major.
- **Nodes**: when the runtime is the module's own, the host passes `runtime_interface` unchanged to the external runtime of that id (valid until `destroy`). An external runtime gets only nodes registered through the C ABI with its runtime id.
- **Per frame**: `DisplayPipeline.render`, `PresenterClient.vsync` and `frameDidPresent`, and `statistics` use structs and do not allocate on the Render thread. A presenter adds its display link with `CFRunLoopGetCurrent()` on the Render thread the host creates.
- **Frame runtime**: `FrameSource` is a vtable of completions in both directions, with the host providing `input`. Micro measures the cost of one continuation allocation per frame.

##### Loading

- **Updates**: update a module that has not been loaded in this process without restarting.
- **Lazy loading**: the manifest's `provides` already names codecs, schemes, and runtime ids. If `scripts/bench.sh launch` goes over budget, register proxy factories from it and load a module when it is first chosen.
- **Limits**: the host does not get `allow-jit`.

##### Installation

- **Localization**: a String Catalog in `Contents/Resources/`; `LocalizedStringResource` resolves against that bundle.

##### SDK and tools

What exists: [SDK](../docs/architecture/modules.md#sdk) and [Module development](../docs/module-sdk.md).

- **More languages**: the contract is only two ABIs, `flow_module.h` and the Shader ABI; every language's SDK is just an implementation of them.
  - **Directories**: a language's SDK goes in `SDK/<lang>`, next to its template. The Swift SDK stays in `Packages/ModuleSDK`, so the `flow-module-sdk` subtree history is not broken.
  - **Layers**: raw bindings generated from the header; a bridge (vtables, ownership, errors, panics and exceptions); an idiomatic API with names matching the Swift SDK.
  - **Checks**: tests compare the bindings with the layout snapshot, and each SDK implements the standard example module and passes `flow-module test --spec`. The capability by language matrix comes from the conformance results.
  - **Languages**: those without a GC that can export C symbols: C, C++, Rust, Swift, and Zig. Go and other languages with a GC are not supported directly: a process can hardly load several copies of their runtimes, and calls across the boundary cost more. Scripting languages run inside a module that embeds their runtime.

#### Official modules

What exists: [Official modules](../docs/architecture/modules.md#official-modules).

- **Badge**: the Modules page and the website mark official modules by `repository`, without a new catalog field. Installing one asks for the same confirmation as any third-party module.

### Module API

- **`ComponentRegistry`**: a `register(_:)` overload for external subtitle sources.

### Module list

#### FFmpeg

- **Bitmap subtitles** (SUB-07): `FFmpegSubtitleDecoderFactory` also decodes them, and a new `FFmpegBitmapSubtitleRendererFactory` draws them.
- **HLS** (what exists: [FFmpeg](../docs/architecture/modules.md#ffmpeg)):
  - WebVTT subtitle renditions; the hls demuxer of FFmpeg 9.0.2 emits no cues.
  - Encryption: AES-128, with `MediaOpenerIO` decrypting `crypto` URLs, and SAMPLE-AES.
  - Switching variants by bandwidth.
  - Reading only the chosen variant's first segment when opening, instead of every variant's.
  - Timestamp jumps at `EXT-X-DISCONTINUITY`, as `ClockTimeline` does for MPEG-TS.
  - Removing `scripts/ffmpeg-hls.patch` once upstream's hls demuxer accepts URLs whose protocol is not built in (as of December 2026 it does not).

#### VideoToolbox

- **Native layouts**: for a new codec, first make a session without `kCVPixelBufferPixelFormatTypeKey` and measure the native output, then request only that layout. Known results: [Decoding](../docs/architecture/engine.md#decoding).
- **HEVC RExt**: open 12-bit hardware decoding after measuring its native layout on a chip that has it. The M4 Max does not (making a session that requires hardware fails), so `support` returns `.none` and FFmpeg decodes in software.
- **ProRes**: once alpha (`y416`) is supported, request the native `y416` for 4444 with alpha to keep it.

#### Metal

- **Frame Graph nodes**: `Metal4FilterNode` takes one frame and gives one (see [Metal](../docs/architecture/modules.md#metal)). Add time windows (neighboring frames, raising `heldInputFrames`) and frame rate changes, and merge consecutive nodes into one kernel as in [DisplayRuntime](#displayruntime).
- **Pointwise nodes** implement `Metal4PointwiseNode: ShaderNode`, which provides a function like `Metal4SamplerNode` instead of dispatching, so they do not split the pass.
- **Built-in nodes**: turn color conversion, chroma upsampling, linearization, overlay compositing, and the fallback scaler, tone mapping, and dither into nodes.

#### GLSL and user shaders

What exists: [UserShaders](../docs/architecture/modules.md#usershaders). A new language, such as Slang, needs only a new front end module next to [GLSL](../docs/architecture/modules.md#glsl).

- **`//!BUFFER` in `.metal`**: an MSL struct cannot reproduce std140 (16-byte `float` array elements and `mat2` columns) without changing the types the user sees. `.metal` needs layout rules of its own, such as data laid out by the MSL struct. Until then such shaders are skipped.
- **Threadgroup memory in `.metal`**: the source goes into a generated struct, so it cannot declare threadgroup memory or program-scope constants. Pass them in from the kernel when needed.
- **Cropping**: `input_size`, `tex_offset`, and `NATIVE_CROPPED` account for cropping once Flow can crop (VID-11).
- **`//!OFFSET`**: `scale` compensates a fixed offset by the output's offset. At 1:1, libplacebo does not resample luma but shifts the other planes instead (measured); investigate the difference.
- **Extra merge pass**: an expression that reads the size of a texture the shader does not `//!BIND`, such as `NATIVE`, binds it and adds a pass that merges planes. Read `NodeContext.nativeSize` for `NATIVE` instead. For other textures, `NodeContext` would have to carry their sizes, a contract change worth it only if the cost shows.
- **First frame**: do not wait for user shaders; compile them in the background, as in [DisplayRuntime](#displayruntime).

#### VapourSynth

What exists: [VapourSynth](../docs/architecture/modules.md#vapoursynth).

- **Seek cost of heavy scripts**: evaluating QTGMC and similar scripts is not measured. If it exceeds the seek budget, keep the VS graph across seeks: frame numbers continue across generations, and the source filter fills in edge frames at a generation's start. That is safe only if frames cached from the old generation are never used.
  - To measure, on a machine with QTGMC's dependencies: add a script to `VapourSynthMeasurementTests` with `import havsfunc` and `havsfunc.QTGMC(video_in, Preset='Slower', TFF=True)`, and run it with the release command in its comments.
  - Take 1080i and 4K, the evaluation at load, and the median keyframe and exact seek. Compare with no nodes (keyframe about 17 ms) and `frameGraphFirstFrameTimeout`, and record the result under VapourSynth's cost in `docs/`.
- **Global state**: not measured: plugins that link Homebrew's FFmpeg (ffms2, bestsource) loaded next to Flow's (different install names and two-level namespaces keep symbols apart, but memory doubles and settings such as `av_log` are separate), and the compatibility of common plugins such as QTGMC.
- **Float output**: offer it once float [frame layouts](#built-in-steps) exist, instead of converting to integers.
- **Preset nodes**: optional nodes with declared parameters, passed through `VapourSynthScript.arguments`. The first is QTGMC, a deinterlacer that takes the field order from the frame (`VideoFrame.fields`), not from a `TFF` parameter. It needs havsfunc (Python) and the plugins mvtools, znedi3 or nnedi3, and fmtconv. mvtools is not in Homebrew and must be built, so end-to-end tests wait for a machine that has them.

---

## Player API

What exists: [`docs/architecture/player-api.md`](../docs/architecture/player-api.md).

### Commands and properties

- **Properties**: `render.governor`, `render.gpu-budget`, `video.aspect`, `audio.delay`; read-only `video.params` (with `video.params.colorspace`), `display.refresh-rate`, and `display.max-refresh-rate`.
- **Commands**: `node.enable`, `screenshot`, `sub.add`.

### Platform integration

- **Windows**: several windows, floating windows, Spaces.
- **File access**: playback history, including the welcome window's recent files, follows moved and renamed files with plain bookmarks (no App Sandbox).
- **Recent files menus** (PLAT-13): the Dock menu and File > Open Recent use the welcome window's source, `PlaybackHistory.recent(limit:)`, not `NSDocumentController`'s recent documents.
- **Accounts for network sources**: user name and password can only be part of the URL, and so appear in `playback.path`, error `detail`, and logs (see [Network](../docs/architecture/modules.md#network)). Flow could ask when the server requires them and store them in the Keychain, keeping the password out of all of these. The UI for asking is an open product decision.
- **Automation**: App Intents, Shortcuts, and AppleScript wrap common Commands (PLAT-03); more `flow://` actions besides [`flow://open` and `flow://install`](../docs/cli.md#url-scheme); `flow` reads Properties and waits for playback to end.
- **External displays**: output to several displays at once.

---

## Audio

What exists: [`docs/architecture/audio.md`](../docs/architecture/audio.md).

### Passthrough

Implemented (see [Passthrough](../docs/architecture/audio.md#passthrough)) but not verified on hardware (PLAY-16); steps in [To verify on hardware](implementation-plan.md#to-verify-on-hardware).

- **Unknown without hardware**: whether the bitstream arrives bit-exact at a receiver that shows its input codec. Also the formats the HDMI driver reports (E-AC-3 needs 192 kHz; TrueHD needs 8 channels at 192 kHz, HBR), whether the IOProc buffer holds the physical format's 16-bit words, and whether the device's format is restored after a crash or a forced quit. The development machine's outputs (MacBook Pro speakers, AirPods) list no non-mixable format, and no Apple silicon Mac has optical output.
- After verification, add the `audio.passthrough` switch to the Settings window.
- **DTS-HD**: only the core is sent. The spdif muxer's `dtshd_rate` can send full DTS-HD (HBR).
- The receiver's decoding latency cannot be queried; users compensate with `audio.delay` once it exists.

---

## Subtitles

What exists: [`docs/architecture/subtitles.md`](../docs/architecture/subtitles.md).

| Task | Implementation | Scope |
| --- | --- | --- |
| Decoding | `FlowFFmpeg` (libavcodec) | Bitmap: PGS, VobSub, DVB, XSUB to `SubtitleEvent.bitmap` |
| Rendering bitmaps | `FlowFFmpeg` | RGBA to IOSurface |

- **Storage size**: `FlowLibass` does not call `ass_set_storage_size`, so libass assumes square pixels. Anamorphic video, and effects that depend on the source size (such as `\blur`), need the source's storage size and pixel aspect ratio in `OverlayTarget`.
- **External subtitle files** (SUB-04): read through a `Demuxer` (libavformat) and decoded completely when opened; matched automatically by file name, dropped by the user, or offered by modules.
- **Intended track**: when the runtime has no `overlay` step or the module with the subtitle renderer is disabled, `sub.track` becomes `nil` and does not come back with the capability (see [Enabling and disabling](../docs/architecture/modules.md#enabling-and-disabling)). Keep the track the user asked for apart from the one enabled, and switch back when the capability returns. Change both paths together, when external modules reach the Display stage or module changes need it.
- **HDR brightness**: a Property for the subtitle white in HDR, 203 nits by default (`DisplayStep.Overlay.hdrWhite`).
- **Dual subtitles** (SUB-06): two `SubtitleRenderer` instances. `RenderLoop`'s `OverlayLayers` gains fields for the second subtitle and the OSD, and `DisplayPipeline.render` takes overlays as the same kind of fixed-field value type, still without allocating.

---

## Observability and testing

What exists: [`docs/architecture.md`](../docs/architecture.md#observability-and-testing).

### Observability

- **`FlowSignpost`**: an interval for each pass; `FlowSignpost.renderPass` is defined but never emitted.
- **Statistics**: add the degradation step, Governor quality levels, and A/V drift to `PlayerStatistics` with their features, in both the statistics OSD and MCP `statistics`.

### Testing

- **Unit tests**: the Governor, with simulated times to check hysteresis.
- **Golden images**: compare every built-in node with a reference picture, within a ΔE or PSNR limit.
- **Conformance corpus**: test videos for each container, codec, HDR format, and subtitle format, including edge cases (VFR, damaged files, very long GOPs).
- **Frame timing**: under too much load, degrade in order without switching back and forth.
- **Fuzzing**: malformed input to demuxing and subtitle parsing with libFuzzer.

---

## Risks

What exists: [`docs/architecture.md`](../docs/architecture.md#risks).

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Dolby Vision correctness | Wrong colors (green and purple in P5) | Build a Dolby Vision corpus early; implement from the specification, compare with libplacebo's output, and check with golden images |
| A node or user shader hangs the GPU | Stutter, dropped frames | Detect a command buffer timeout and bypass the node; a GPU time signpost per module and shader |
| mpv shader compatibility | Output differs from mpv, or the shader does not compile | Follow libplacebo's semantics; regression tests of common shaders against mpv's output, which today run only on request (`FLOW_POPULAR_SHADERS`) |
| Bluetooth and AirPlay report wrong output latency | A/V out of sync | `audio.delay` to compensate by hand; consider another `AudioOutput` built on `AVSampleBufferAudioRenderer` and `AVSampleBufferRenderSynchronizer` |
| FFmpeg security (malformed files) | Crash, vulnerability | Fuzzing |
| License violations (models) | Cannot distribute | Review neural network models against `THIRD_PARTY_NOTICES.md` before adding them, as for dependencies |
| VapourSynth runs in process | A plugin or Python crash ends Flow; its global state conflicts with Flow's (see [VapourSynth](#vapoursynth)) | Record the compatibility of common plugins. If necessary, move back to an XPC helper: the segment interface stays `FrameSource`, so nothing outside the module changes |
