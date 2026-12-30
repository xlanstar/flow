# Rendering

> The Display Graph design, and the full path from reading a file to showing a frame. See [`architecture.md`](../architecture.md) for the overview.

## Overview

The Display Graph runs at most once per vsync. It takes one frame and produces one, never blocks, and never depends on future frames. `FlowGraph` compiles it into a `DisplayPlan`, and `FlowMetal` executes the plan. With only the built-in steps of the `DisplayRuntime`, everything fuses into one compute pass ([ADR 16 and 17](../architecture.md#decisions)). Without a [Frame Graph](#frame-graph), decoder output goes straight into the `FrameQueue`:

```mermaid
flowchart LR
    Dec["VideoDecoder"] -->|"VideoFrame<br/>(IOSurface CVPixelBuffer)"| Sink["VideoFrameSink"]
    Sink --> L["SeekLandingFilter"]
    L --> W["FrameQueueWriter"]
    W --> FQ["FrameQueue"]
    FQ --> RL["RenderLoop<br/>(Render thread)"]
    RL -->|"render(frame, overlay, for: vsync)"| DP["DisplayPipeline<br/>(Display Graph)"]
    DP --> Drawable["CAMetalDrawable"]
```

## Threads and components

| Thread | Components | Work |
| --- | --- | --- |
| Main | `PlayerSession`, `DisplayOutput`, `DisplayBinding`, `DisplayCompiler`, `MetalVideoView`, `MetalLayerPresenter` (layer configuration) | Control plane: compiles the Display Graph, makes pipelines, updates `DisplayTarget`. Never compiles pipeline states |
| Background task | `DisplayBinding` -> `DisplayRuntime.preparePipeline` -> `Metal4Context` | Prepares a plan: compiles the pipeline states it needs for the first time (see [Compilation](#compilation)) |
| `Flow.Demux` | `DemuxWorker`, `FFmpegDemuxer` | Reads packets into the `PacketQueue` |
| `Flow.VideoDecode` | `VideoDecodeWorker`, `VTVideoDecoder` | Sends packets to VideoToolbox; pushes the remaining frames when `drain` runs at EOF |
| VideoToolbox callback | `FrameReorder` -> `VideoFrameSink` -> `SeekLandingFilter` -> `FrameQueueWriter` | Orders frames by POC, corrects PTS, pushes into the `FrameQueue`, publishes each generation's first frame and end |
| `Flow.Render` | `CAMetalDisplayLink` -> `PresenterBridge` -> `RenderLoop` -> `Metal4DisplayPipeline` -> `FrameSubmitter` | Selects a frame and overlay each vsync, encodes, submits |
| GPU and Metal feedback | `Display.metal` (kernel `flow_display`), commit feedback, `PresentationLog` | Runs the passes; reports GPU time, errors, and actual display times |

Ownership:

- `DisplayOutput` lives as long as `PlayerSession`. It owns the Render thread, the attached surface, and a `DisplayRoute`: the presenter, its paired runtime and `DisplayConnection`, and the `PresenterBridge`.
- `DisplayBinding` is made per load. It owns that media's `RenderLoop` and `DisplayCompiler`, hands new pipelines and the `FrameRateRange` to the Render thread, applies the plan's output once its pipeline is built, and gives subtitles their `OverlayTarget` (see [Overlay queue](subtitles.md#overlay-queue)).
- Bindings of a replaced load and the next one can overlap on one connection. When the last one unbinds, the core calls `releaseIdleResources` (see [Runtime interface](#runtime-interface)).

`VideoFrameSink` drops frames of old generations. `SeekLandingFilter` holds back frames before the landing point (exact seek and [frame stepping](engine.md#frame-stepping)). Their downstream is a generic parameter (`VideoFrameWriter`), not an existential. `RenderLoop` is made of these parts, all used only on the Render thread:

| Component | Work |
| --- | --- |
| `DisplayTimebase` | Reads the clock once per vsync and computes the media time at display; while the clock is stopped, asks `SyncController` to start it (see [Clock and A/V sync](engine.md#clock-and-av-sync)) |
| `DisplaySync` | With a cadence, counts the refresh grid; while `display-resample` is locked, gives the grid time and drives the clock |
| `FrameScheduler` | Takes the due frame through `FrameSelector`. Counts dropped frames, including a frame whose render was `deferred` and that a later one replaced. Frames that `catchUp` takes count as hidden. Frames a seek discards count as neither |
| `FrameStepper` | Steps forward while the clock is stopped: takes the next queued frame, or waits for the decoder, and holds the clock at it |
| `OverlayLayers` | One fixed field per overlay layer (subtitles), chosen by display time |
| `VideoProgress` | Publishes the selected frame, whether the generation was displayed or drained, and how late the video is |
| `VSyncControl` | Starts and stops vsync and the fallback timer (see [Idle and stalls](#idle-and-stalls)) |

The Render thread is soft real-time (see [Thread classes](engine.md#thread-classes)):

- **Display link**: `CAMetalDisplayLink` is added to the Render thread's run loop, so its callbacks land there. Drawables come from `Update.drawable`, not `nextDrawable`, which can block for up to 1 second.
- **First frame**: the exception, for PERF-02. A drawable from the link reaches the screen about 41 ms (120 Hz) or 50 ms (60 Hz) after the callback, whatever `preferredFrameLatency` is; one presented at once takes about 27 ms (120 Hz, M4 Max, macOS 27.2). So until the first frame is drawn, vsync comes from a run loop timer at the nominal interval, and drawables come from `nextDrawable`, which does not wait because no link drawable is in use. The link is made after that, paused if vsync was stopped meanwhile (PERF-04).
- **Drawable count**: `CAMetalDisplayLink` decides it, ignoring `maximumDrawableCount` and `preferredFrameLatency`: 4 up to 60 Hz, 5 at 120 Hz (M4 Max, macOS 27.2).
- **Priming**: the first two drawables a new `CAMetalLayer` presents report `presentedTime` 0 although they reach the screen (M4 Max, macOS 27.2). Left alone, the first frame would go unreported, and `launch` would measure it about 85 ms late. So once `MetalVideoView` is in a window, the layer has a device, and no plan has set a drawable size, `primeLayer` presents two black drawables in the background. The first-frame timer waits for them, so they never cover the first frame.
- **No waiting for the GPU**: slots limit the frames in flight; when all are busy the frame is skipped (see [`Metal4DisplayPipeline.render`](#metal4displaypipelinerender)).

## Frame Graph

The Frame Graph sits between the decoder and the `FrameQueue`. It pulls frames in PTS order, ahead of the playback position, so it can read neighboring frames and change the frame rate. It is a chain of segments run by `FrameRuntime`s.

```mermaid
flowchart LR
    Dec["VideoDecoder"] --> Sink["VideoFrameSink"] --> Root["RootFrameQueue"]
    Root -->|next| S1["Segment 1"] -->|next| S2["Segment 2"]
    S2 -->|next| L["SeekLandingFilter"] --> W["FrameQueueWriter"] --> FQ["FrameQueue"]
```

**Stream contract**

- Everything is a `FrameSource` (`spec`, `next()`, `reset()`, `reset(landing:)`). The core makes one `next()` call at a time and resets only between them, so state only they touch needs no lock.
- Each seek generation is a separate stream: it starts at the keyframe before the landing point and ends when `next()` returns `nil`. Total frame count and duration may be unknown.
- Output frames carry their own `pts` and `duration`. A segment whose `spec.frameRate` differs from its input's retimes; the core then clears its `spec.timeGrid`, and otherwise keeps the input's (see [Core protocols](engine.md#core-protocols)).
- The core checks each segment's times: PTS strictly increases. Measured from the first input frame, the end of the output runs ahead of the input by at most one output frame, and behind by at most one output frame plus `heldInputFrames + 1` of the longest input frames. A frame lasts until the next one here, so a hole in the input counts as part of the frame before it. At the end of a generation the two differ by at most the last output frame.

**Compilation**

- `FlowGraph` compiles `render.frame-nodes` into a `FramePlan` in the user's order. Consecutive nodes of one runtime form one segment; entries left out keep a reason.
- A segment is skipped when `makeSegment` throws, or when its output layout is not accepted by the next segment (for the last one, `DisplayRuntime.acceptedPixelFormats`). The plan then compiles again without its entries, so neighbors of the same runtime may merge.
- If the first segment does not take the decoder's layout, the core switches to a decoder that outputs one it takes, as at load. The segment is skipped only if no decoder can.
- `makeSegment` may block. It runs on a GCD global queue, not a shared serial one, so a stuck segment does not hold up the next media. Past the time limit it is abandoned (`not built within ...`): the build goes on without it, and whatever the call made is released when it returns. A call that never returns keeps its GCD thread and its `input` forever. Runtimes must allow concurrent calls.

**Changing the list**

- A change to `render.frame-nodes`, `render.node-types`, or the registered components recompiles in the `PipelineCommandQueue`, with pending changes merged into one. An equal plan (same entries, arguments, nodes, runtimes) rebuilds nothing. `PlayerNodeType.files` is not in the plan, so importing a file rebuilds nothing.
- For a different plan, earlier bypasses are cleared. If the decoder's output fits the new first segment and its frame budget suffices, only the segments are rebuilt, in the background. Otherwise `VideoPathFactory` makes a new path (decoder and root queue). Either way the old one keeps running until the switch.
- The switch decodes again from the playback position in a new generation. The Display Graph follows through `DisplayBinding.setSource`; if only `frameRate` or `timeGrid` changed, the plan is not recompiled, only pacing and frame timing.

**Execution**

- **Root**: `VideoFrameSink` writes into the `RootFrameQueue`, which is also the first segment's input. The Video decode thread pauses at its high water and is woken at the low water (see [Batched wakeups](engine.md#batched-wakeups)). The root drops only frames of old generations. A pull ends when it meets a newer generation, or when a replaced decoder changed the layout.
- **Stage**: `FrameGraphStage` handles one generation at a time. On a seek it cancels the pull task, waits for it, resets the segments root first, and starts a new pull. This is not a hot path: Swift Concurrency, locks, and allocation are allowed. A segment must return soon after its task is cancelled, because the seek waits for it.
- **Landing point**: `SeekLandingFilter` comes after the last segment and judges by output PTS. The root passes on the frames before the landing point, so segments that read neighbors miss none. `reset(landing:)` tells the last segment where an exact seek or a frame step lands: outputs that another one starting before the landing follows are never shown, so they may be any picture, with the right times. The other segments get `nil`, because their outputs are read by the next one. A segment that does not implement it gets a plain `reset()`.
- **Read-ahead**: the pull task fills the `FrameQueue` to absorb jitter: `frameGraphPrereadSeconds` (0.5 s, at 30 fps if the rate is unknown) of the output, at most `frameGraphPrereadBytes` (256 MiB), and between `videoFrameHighWater` (5) and 63 frames. That is 12 frames for 1080p24, 30 for 1080p60, and 10 for 4K 10-bit.
- **Wakeups**: at the read-ahead depth the task suspends. The Render thread resumes it once per batch (`videoFrameHighWater - videoFrameLowWater` frames), without allocating or blocking.
- **Frame budget**: each segment gets its share through `maxHeldFrames` (see [Frame budget](engine.md#frame-budget)).

**Failure and bypass**

- When a segment's `next()` throws, runs past its time limit, or breaks the time checks, the core records and logs the reason, rebuilds the chain without that segment's entries, and decodes again from the playback position. If a newer generation already started (a seek), only the output spec is updated.
- The stage pulls no newer generation until the control plane has applied the rebuild, so the `FrameQueue` never mixes frames of different specs. If the new first segment does not take the decoder's layout, the control plane makes a new path.
- The time limit covers only the segment's own time, not waiting for the root. It uses suspending time, so Mac sleep does not count. It is `frameGraphFirstFrameTimeout` (10 s) for a generation's first frame and each `makeSegment`, and `frameGraphFrameTimeout` (1 s) for later frames. Both are far above what VapourSynth needs (1-50 ms to evaluate a simple script, at most about 5 ms per 4K frame including copies), so they catch only hung or hopelessly slow segments.

**Without nodes** there is no stage and no root queue; the path is the one in the [Overview](#overview). If every segment is bypassed during playback, the stage pulls the root directly. Thumbnails do not use the Frame Graph.

**Statistics**

- `PlayerStatistics.frameSegments` has one item per segment: runtime, nodes, bypass reason, output frames, the time spent in the segment's own `next()` (copies and conversions included, upstream excluded), and output frame rate. Counters only grow. A bypassed segment keeps its row, rebuilt segments of the same entries continue counting, and changing `render.frame-nodes` starts from 0.
- `prereadFrames` counts processed frames waiting in the `FrameQueue`. `nodes` lists each entry with its segment or skip reason.
- The statistics OSD shows only the first line of a reason, cut to 48 characters. The Processing page (see [Settings window](../settings.md#settings-window)) and MCP `statistics` show it in full.

## Node types and parameters

Users add node types. Each entry of a list makes one instance with its own arguments: `render.frame-nodes` for the Frame Graph, `render.display-nodes` for the Display Graph, by the type's `graph`. One type can have several instances, such as two VapourSynth scripts. A type comes from a module (including third-party ones through the C ABI, see [External modules](modules.md#external-modules)) or from a file the user imported (see [UserShaders](modules.md#usershaders)); the core does not tell them apart.

Nodes a module offers without per-instance arguments, such as scalers and sharpen, are registered directly with `register(_: any RenderNode)`. Global Properties configure them (`render.scale`, `render.sharpen`), so they work in `input.conf` and with `cycle`, which list instances do not. `render.node-types` lists only `NodeType`s.

```swift
// FlowModuleAPI; registered with ComponentRegistry.register(_:), which throws .duplicate for a repeated id
public protocol NodeType: Sendable {
    var id: String { get }                       // An entry's `type`, e.g. vapoursynth.script
    var title: LocalizedStringResource { get }
    var runtime: RuntimeID { get }
    var graph: NodeGraph { get }                 // .frame (default) or .display, known without make
    var parameters: [NodeParameter] { get }
    var isAddable: Bool { get }                  // false if the module writes the entry itself (SVP); default true
    /// Any thread but the main actor, possibly several at once; may block. Arguments are normalized by `parameters`.
    /// One instance may be several nodes.
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode]
    /// Must not block. Whether the nodes from `make` take the changed arguments; default false.
    @MainActor func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool
    func files(for parameter: String) -> [String] // Imported names of a `.file` parameter; default empty
}

// FlowPlayerAPI
public struct NodeParameter: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case number(ClosedRange<Double>, isInteger: Bool)
        case bool
        case choice([String])
        case file(extensions: [String])          // The name of an imported file
    }
    public var name: String                      // Key in the entry
    public var title: LocalizedStringResource
    public var kind: Kind
    public var defaultValue: PropertyValue
}
```

- **Lists**: both are arrays of objects (`[{type, bypass, ...parameters}]`) with the same format and normalization. They are saved in `settings.json` only, never as per-file overrides. The read-only `render.node-types` lists the registered types and follows modules as they activate and deactivate. There are two lists because the graphs have different order semantics ([ADR 4](../architecture.md#decisions)), and because `FramePlan` compares nodes by entry index: in one list, adding a Display instance would rebuild the Frame Graph.
- **Normalization**: `FlowController` normalizes entries by the type's `parameters`.
    - Numbers are clamped. A value of the wrong kind takes the default and is reported as a settings issue (such as `[0].radius`). Missing parameters get defaults, and a missing `bypass` is `false`.
    - An entry without a non-empty string `type` makes the whole value invalid. Unknown keys and types are kept as they are, and normalized again if the type is registered later.
    - Registration stops on invalid parameters: duplicate names, `type` or `bypass` as a name, a range that is not finite or not within `Int`, or a default that does not normalize to itself.
- **Frame entries left out**, each with a reason: `bypass` is `true`, the type is missing or belongs to the Display Graph, `make` throws or returns nothing, or a node is not placed `.frame` or not on a `FrameRuntime`.
- **Display instances**: `DisplayNodeInstances` belongs to `PlayerSession`, not to a media. It makes the nodes when `render.display-nodes` or the registered types change, then hands them to the binding together with the modules' nodes; the old nodes run meanwhile. Entries are left out for the same reasons as above, mirrored (such as `frame node type in the Display list`). A failed `make` is not retried until the list or the types change.
    - **Reuse**: an entry reuses nodes of the same registration and arguments, so reordering makes nothing again. Otherwise the instance that was at the same index is asked to `update`. Otherwise `make` runs, one entry after another.
    - **Changes during a build** stop it before its next entry; it then starts again from the latest list.
    - **Bypass**: a bypassed entry still makes its nodes, but plans leave them out, so toggling is immediate. Its skip reason is always `bypassed`, whatever else is wrong with it.
- **Arguments** reach `configure` through `NodeContext.arguments` (empty for a module's own nodes). When `update` returns `true`, the graph recompiles with the new arguments. `update` only answers whether `configure` can take them; it must not change what `encode` reads.
- **Statistics**: a `NodeStatus` has the instance's `type` and, in `position`, the hook and the entry index. `savesTexture` marks a node that only saves a texture. Display entries without nodes, such as a shader that failed to compile, come last with a `nil` hook, also without video. Rows follow the applied plan and can lag behind the list, so a frontend matches a row only if its type agrees.
- **File parameters** name only imported scripts and shaders (`""` for none). A value with `/` or a leading `.` is invalid. MCP, the CLI, and `flow://` can write the lists, so accepting paths would let them run arbitrary Python. Files are imported only in the UI, through a module's `NodeFileImporter` (see [Module UI](modules.md#module-ui)).

## Display Graph

### Runtime interface

The core defines only the runtime interface and depends on no GPU API ([ADR 12](../architecture.md#decisions)). A runtime combines `DisplayRuntime`, `ImageRuntime`, and `FrameRuntime` as needed: `Metal4DisplayRuntime` implements all three, `VSRuntime` only `FrameRuntime` (see [Module list](modules.md#module-list)).

```swift
// FlowModuleAPI
public protocol NodeRuntime: AnyObject, Sendable {
    var id: RuntimeID { get }                // Unique; registering a repeated id throws RegistrationError.duplicate
}

/// `reason`: a short English phrase for logs and PlayerError.detail
public enum Acceptance { case accepted, rejected(reason: String) }

/// Runs the Display Graph and provides the built-in steps
public protocol DisplayRuntime: NodeRuntime {
    /// Frame layouts it samples directly (zero-copy); the core negotiates them with the video decoder
    var acceptedPixelFormats: Set<VideoPixelFormat> { get }
    /// Built-in steps it runs; FlowGraph compiles only these
    var supportedSteps: Set<DisplayStep.Kind> { get }
    /// Most frames a pipeline keeps after render returns; counted in the frame budget
    var maxFramesInFlight: Int { get }
    /// Control plane. Whether it can draw into the presenter
    func accepts(_ presenter: any Presenter) -> Acceptance
    /// Control plane, once per pairing. The result owns what drawing into the presenter needs
    func connect(_ presenter: any Presenter) throws -> any DisplayConnection
    /// Control plane, must not block. Whether makePipeline would build no expensive state (pipeline states). Default true
    func isPipelinePrepared(for plan: DisplayPlan, nodes: [any ShaderNode]) -> Bool
    /// Off the main actor and the Render thread. Builds and keeps that state; leaves failures to makePipeline. Default: nothing
    func preparePipeline(for plan: DisplayPlan, nodes: [any ShaderNode]) async
}

/// Runs Frame Graph segments (see Frame Graph)
public protocol FrameRuntime: NodeRuntime {
    /// Any thread but the main actor
    func requirements(for nodes: [any RenderNode]) -> SegmentRequirements
    /// Background, may block, may be called concurrently. Consecutive nodes of this runtime become one segment that pulls
    /// from input and holds at most maxHeldFrames of its outputs at once
    func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource
}

public struct SegmentRequirements: Sendable, Equatable {
    public var pixelFormats: [VideoPixelFormat]  // Input layouts, preferred first, including those it converts itself
    public var heldInputFrames: Int              // Input frames it holds (time window, threads)
}

/// A module's image processing node; its runtime casts it to its own node protocol
public protocol RenderNode: AnyObject, Sendable {
    var descriptor: NodeDescriptor { get }
    var runtime: RuntimeID { get }
    /// 0 is the highest. Levels keep the NodeSpec, so the runtime calls it between two frames without recompiling
    func setQuality(_ level: Int)
}
/// Display Graph node: its runtime encodes GPU work synchronously, without blocking. Alone in its pass, unless a sampler
public protocol ShaderNode: RenderNode {
    /// Control plane, each time the graph compiles. Throwing leaves the node out of this plan
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures
}
/// Frame Graph node: may be asynchronous, use the CPU or an external runtime. The segment decides the output
public protocol FilterNode: RenderNode {}

public enum NodePlacement: Sendable, Equatable {
    case frame                               // Frame Graph, in the user's order; the runtime is a FrameRuntime
    case display(Hook)                       // Display Graph, at a hook
}

public struct NodeSpec: Sendable, Equatable {
    public var texture: TextureSpec          // Size and TextureFormat
    /// Normalized offset of the samples from the source's (mpv `NAME_off`); the scaler compensates
    public var transform: TextureTransform
}

public struct NodeTextures: Sendable, Equatable {
    public var output: NodeSpec
    public var scratch: [ScratchTexture]     // Alive only in the node's pass; none for a sampler
    public var state: (any NodeState)?       // What encode reads in this plan; NodeState is AnyObject & Sendable
}

/// Textures of nodes and plans; a drawable has a DisplayPixelFormat
public enum TextureFormat: String {
    case r16Float, rg16Float, rgba16Float, r32Float, rg32Float, rgba32Float
}

/// A runtime paired with one presenter; released on the control plane after all its pipelines
public protocol DisplayConnection: AnyObject {
    /// Control plane. NodePass and sampler fetches run the nodes by index, and encode gets the state at the same index.
    /// Called again when the plan or states change, so the runtime caches expensive state
    func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode], states: [(any NodeState)?]) throws -> any DisplayPipeline
    /// Control plane, after every pipeline of this connection is released. Frees held frames, textures of decoded
    /// surfaces, and memory kept for later pipelines; may wait briefly for the GPU
    func releaseIdleResources()
    /// Any thread. Counters of every pipeline of this connection
    var statistics: DisplayCounters { get }
    /// Any thread; unlike statistics, reading does not make the runtime measure more. GPU time of each pass if the latest
    /// pipeline is for plan, else empty. Default empty
    func passTimes(for plan: DisplayPlan) -> [DisplayPassTime]
}

public struct DisplayPassTime: Sendable, Equatable {
    public static let recentFrames = 8
    public var frames: UInt64                // Frames timed
    public var time: UInt64                  // Total nanoseconds
    public var recentMinimum: UInt64         // Least of the latest recentFrames timed frames; 0 until that many
}

public protocol DisplayPipeline: AnyObject {
    /// Render thread, at most once per vsync; must not block. The core skips the call if the frame, overlay, plan, and any
    /// headroom the plan follows are unchanged. Draws only into a drawable of the plan's output
    func render(_ frame: VideoFrame, overlay: OverlayFrame?, for vsync: VSyncTiming) -> RenderResult
}

/// deferred: not drawn (no drawable, GPU busy, drawable not of the plan); the core tries again at the next vsync.
/// rejected: this pipeline can never draw the frame (such as another pixel format)
public enum RenderResult { case committed, deferred, rejected }
```

|  | `FlowGraph` (core) | `DisplayRuntime` (module) |
| --- | --- | --- |
| Topology | Orders the built-in steps, inserts nodes at hooks, splits passes | - |
| Specs | Resolves color, applies geometry, computes the letterbox, calls `configure` | - |
| Resources | Plans the [texture table](#texture-table), estimates cost (`DisplayCost`) | Texture caches, uniform ring, residency sets, the heap, aliasing |
| Execution | - | Encoding, submission, pipeline cache, GPU timing |

The core chooses presenter and runtime as a pair ([ADR 22](../architecture.md#decisions)):

- **Pairing**: on `attach`, each `PresenterFactory` in order makes a presenter, which the first runtime that `accepts` it connects to. A failed `connect` moves on to the next accepting runtime, then to the next factory. If all fail, `allCandidatesFailed` lists every error and rejection reason.
- **Loading**: `DisplayOutput.prepare` settles the pair before the media is built, so the video decoder negotiates its layout with the runtime's `acceptedPixelFormats` (see [Decoding](engine.md#decoding)). If a load would now choose another presenter or runtime because modules changed, it pairs again on the kept surface; failure ends the load with `displayFailed`. Without an attached surface, video is not decoded. A surface attached during a load is used from the next one.
- **Division of work**: the presenter only provides each vsync's destination, applies `DisplayPlan.Output`, and reports display times. The `DisplayConnection` owns the GPU resources that draw into it. The concrete interface between them (`MetalPresenter` in `FlowMetal`) is private to the module.
- **Built-in steps**: `chromaUpsample`, `yuvToRGB`, and bilinear `scale` are required. A plan that needs a missing one is rejected with `DisplayGraphError.unsupportedStep`, even before the target has a size. Without an optional step:

    | Missing | Effect |
    | --- | --- |
    | `colorAdjust`, `dither` | Left out |
    | Any step of a scaling light | Scaling works in gamma |
    | `linearize`, `toneMap`, or `encode` | The compositor tone maps; if it cannot, the plan is rejected |
    | `overlay` | As without a subtitle renderer: subtitles are off (see [Contract](subtitles.md#contract)). If playback moves to such a runtime, `sub.track` turns off, and the user must choose a track again later |

    Nodes at hooks that are never reached (`linear`, `sigmoid`, `tonemap`) do not bind; `PlayerStatistics.nodes` says why.
- **Statistics**: runtimes record atomic counters, without locks or allocation. The core reads them only when `PlayerAPI.statistics` is read (see [Statistics](player-api.md#statistics)). `passTimes(for:)` also drives the slow-node bypass (see [Compilation](#compilation)).
- **Images**: an `ImageRuntime` draws single frames of a `DisplayPlan` into new images, without a presenter, for [thumbnails](engine.md#thumbnails).
- **Release**: a pipeline may hold its connection strongly. The core releases pipelines on the Render thread first and the connection on the control plane after, so only the control plane ever waits for the GPU. The connection survives loads. `releaseIdleResources` runs when the last binding unbinds (stop, next file, failure), not when a pipeline is replaced.

#### Plan invariants

Every plan `FlowGraph` compiles meets these conditions. Runtimes rely on them without checking; `makePipeline` and `ImageRenderer.render` throw only for plans the runtime itself cannot run. `PlanInvariants` in `FlowGraphTests` checks each one against golden plans and combinations of inputs.

- **Passes**: at least one. Exactly one fused pass fetches `source` or `sourceTextures`. Before it come only nodes at the plane hooks and `planes` merges; after it only node bindings read decoded planes. The last pass writes the target, every other a texture.
- **Texture table**: exactly the textures the passes write. Names are unique, each is written once, and `OUTPUT` and the decoded planes `PLANE0` to `PLANE2` are never among them. A pass reads only textures written by earlier passes, or decoded planes (a redraw also reads `OUTPUT`).
- **`writesOutput`**: true exactly when the plan has an `overlay` step and more than one pass.
- **Nodes**: `DisplayStep.Node.index` points into the `nodes` of `makePipeline`, and `id`, `isSampler`, and `readsInput` match that node. A `NodePass` is never a sampler; a sampler is only a fetch.
- **Source steps**:
    - Reading decoded planes, `chromaUpsample` is present exactly for 4:2:0 and 4:2:2. With textures in place of planes, or merging them, it is present exactly when chroma and luma (or the merged size) differ. Its subsampling is the source's.
    - `yuvToRGB.bitDepth` is the source's. With the identity matrix, the source is 4:4:4 or GBR and no texture replaces a plane. A GBR source always has the identity matrix.
    - `colorAdjust` has the source's transfer function and a gamma above 0.
- **Light**: each light step continues from the light the previous step left, across passes too; nodes do not change the light. `linearize` goes from the source signal to display-linear light, `sigmoidize` from linear to sigmoid, `unsigmoidize` back with the same parameters, and `delinearize` back to the signal. `toneMap` works in linear light, and `encode` goes from linear light to the output. `linearize` and `delinearize` use the source's transfer function. `overlay` and the target get the source signal, or the encoded picture when the graph tone maps PQ or HLG.
- **Output**: `OutputColor.isValid`. The output primaries have `chromaticities`. `encode` converts from primaries with `chromaticities` to the output's, with the output's transfer function. There is at most one `overlay`, with the output's primaries and its PQ, HLG, or linear curve, else sRGB.
- **Dither**: only in the pass that writes the target, at the drawable's bit depth; never for a floating-point drawable.
- **Tone mapping**: `toneMap.sourcePeak` is 203 to 10000 nits. `targetPeak` is `nil` exactly when `DisplayPlan.followsHeadroom`, else above 0.

### Built-in steps

Steps are listed in hook order; within one pass they run in the field order of `FusedPass` (see [Pass splitting](#pass-splitting)).

```mermaid
flowchart LR
    L[("plane 0 (Y')")] --> Y2R
    C[("plane 1 (CbCr)")] --> CU
    CU["chromaUpsample<br/>bilinear<br/>size = source"] --> Y2R["yuvToRGB<br/>matrix, range, bitDepth<br/>size = source"]
    Y2R --> CA["colorAdjust (if adjusted)<br/>size = source"]
    CA --> LI["linearize -> sigmoidize<br/>(if a scale node scales, by render.scale-light)<br/>size = source"]
    LI --> SC["scale<br/>bilinear or a scale node<br/>size = output"]
    SC --> UN["unsigmoidize -> delinearize<br/>(paired with linearize)<br/>size = output"]
    UN --> TM["linearize -> toneMap -> encode<br/>(if the graph tone maps)<br/>size = output"]
    TM --> OV["overlay (with an overlay queue)<br/>size = output"]
    OV --> DI["dither (drawable less precise)<br/>size = output"]
    DI --> T[("target")]
```

- **Chroma upsampling**: bilinear; left out for 4:4:4, GBR, and luma alone. The position follows `ColorInfo.chromaLocation`, left (co-sited) if unspecified. H.273 defines locations only for 4:2:0, so 4:2:2 uses only the horizontal part.
- **Frame layouts**: `VideoPixelFormat` describes a layout by properties (planes, subsampling, bit depth, sample alignment, color model), none with alpha. The graph and the runtime read the properties and never branch on the name.

    | Layout | Names |
    | --- | --- |
    | Two planes, 4:2:0 / 4:2:2 / 4:4:4 | `nv12`, `p010` / `nv16`, `p210`, `p216` / `nv24`, `p410`, `p416` |
    | Three planes | `yuv420p`, `yuv422p`, `yuv444p`, and each with `10` and `12` appended |
    | Three planes, G, B, R | `gbrp`, `gbrp10`, `gbrp12` |
    | Luma alone | `gray`, `gray10`, `gray10le`, `gray12le` |

    - Two-plane 10-bit and `gray10` keep the bits at the top of 16-bit samples; three-plane layouts, `gray10le`, and `gray12le` at the bottom, as FFmpeg does. `p216` and `p416` fill the sample; they are ProRes's native output.
    - Range always comes from `ColorInfo`, not from the CoreVideo type. For layouts CoreVideo lacks, Flow registers its own pixel format types (such as `Fy22`), so pools and plane queries work as with system types.
    - Luma alone has no chroma texture; the kernel uses neutral chroma.
- **YUV to RGB**: dequantizes by matrix, range, and bit depth into non-linear R'G'B'. The step has four matrices: BT.601, BT.709, BT.2020 NCL, and identity. `DisplayGraph` approximates the rest: BT.470BG and FCC as BT.601; BT.2020 CL and ICtCp as BT.2020 NCL; anything else as BT.709. Identity means G, B, R in the Y', Cb, Cr samples, all at luma's range. GBR layouts always use it. H.273 allows it only with 4:4:4, so other Y'CbCr layouts that claim it are treated as BT.709.
- **Color adjustment**: `video.brightness`, `video.contrast`, `video.saturation`, and `video.gamma` (integers from -100 to 100, 0 is neutral) add a pointwise `colorAdjust` before the `main` hook, in the same pass. With all at 0 the step is left out. The order and mapping are mpv's: saturation by `1 + v/100` around luma, contrast by `1 + v/100` around black, brightness adds `v/100`, then `x^(1/g)` with `g = 8^(v/100)`. Values below 1e-6 count as black before gamma, or it would amplify rounding errors into visible gray.
    - **Light**: SDR is adjusted in the source's non-linear R'G'B'. PQ and HLG encode reference white near 0.58 and 0.75, where the same adjustment would be several times stronger. They are instead adjusted in display light with 203 nits (BT.2408) as 1, encoded with a 1/2.4 power, then converted back. Below reference white HDR behaves like SDR; highlights scale in proportion and are not clamped.
    - **Thumbnails** ignore adjustments, so changing one does not redraw them.
- **Tone mapping**: either the compositor or the graph tone maps PQ and HLG, never both. In the graph, the picture after `scaled` is display-linear (1 is 203 nits). Then a node at `tonemap` or the built-in `toneMap` runs, followed by `encode`.
    - **`toneMap`**: BT.2390 EETF on max(R, G, B), which keeps the hue. The source peak is MaxCLL, else the mastering display's peak, else 1000 nits (HLG always 1000), adjusted for `colorAdjust` and kept within 203 to 10000. The target peak is SDR white, or `nil` to follow the display: the runtime then uses `VSyncTiming.headroom` x 203 nits each frame, without recompiling.
    - **`encode`**: converts to the output primaries in linear light, then applies the sRGB curve or keeps extended linear. Extended linear does not clamp; BT.2020 colors outside Display P3 stay as negative values.
    - **`render.tonemap`**:

        | Value | Effect |
        | --- | --- |
        | `auto` (default) | The compositor if it can tone map the source; else the graph, with the first `tonemap` node that binds, or `toneMap` |
        | `system` | The compositor; as `bt2390` if it cannot |
        | `bt2390` | `toneMap` |
        | A node id | That node, or `toneMap` if it does not exist or bind |

        The read-only `render.tonemappers` lists the node ids. Statistics report the one in effect as `toneMapper`.
    - **Fallback**: if a node fails, `toneMap` replaces it. Playback never switches between compositor and graph because of a failure, which would make the brightness jump.
- **Overlay**: added when an overlay queue is attached, from the first plan if a subtitle track plays. It is pointwise and joins the last pass. The runtime draws the `OverlayFrame` over the picture and the letterbox. If it was drawn for another target size, it is scaled in proportion and centered. Overlays are premultiplied sRGB, blended in the output's encoding. Into a fixed-point drawable, the picture under the overlay is clamped to [0, 1] first, so the result does not depend on the number of passes.

    | Output | Conversion |
    | --- | --- |
    | SDR | To the output primaries in linear light, then the sRGB curve; unchanged on BT.709 |
    | PQ, HLG | White at 203 nits (`Overlay.hdrWhite`), to the output primaries, then PQ, or HLG with the 1000-nit OOTF. Brightness does not depend on the video, and subtitle modules need no HDR knowledge |
    | Extended linear | White at 1, to Display P3, not encoded |
- **Dither**: comes last, after the overlay, and joins the last pass. It adds an 8x8 Bayer threshold of less than one drawable step, so gradients do not band. Floating-point drawables get none. It costs a few integer operations per pixel and no extra pass. `render.dither`:

    | Value | Effect |
    | --- | --- |
    | `auto` (default) | Only when the picture has more precision than the drawable: a deeper source, or any step beyond Minimal's. Uses the first `dither` node that binds, else the ordered dither, which never adds a pass of its own after a node |
    | `no` | None |
    | `ordered` | The ordered dither into any fixed-point drawable |
    | A node id | That node, or the ordered dither if it does not exist or bind |

    The read-only `render.ditherers` lists the node ids. Thumbnails are not dithered.
- **Scaling light**: when a `scale` node scales, `render.scale-light` picks the light it works in. Light is display-linear with 1 at SDR white: SDR as BT.1886 with zero black (a 2.4 power), PQ and HLG as for color adjustment. A scaler's negative undershoot becomes black. The sigmoid is mpv's (center 0.75, slope 6.5, on light clamped to [0, 1]) and avoids ringing at dark edges.

    | Value | Effect |
    | --- | --- |
    | `auto` (default) | Sigmoid when scaling up, linear when either axis scales down. Gamma for PQ and HLG, as in libplacebo: linear light rings at extreme contrast, and sigmoid holds only [0, 1] |
    | `linear` | Linear light |
    | `sigmoid` | Sigmoid; linear for PQ and HLG |
    | `gamma` | No light steps; the scaler works in the source's transfer function |

    Bilinear scaling and 1:1 always use gamma, so the plan stays the same as Minimal's.
- **Geometry**: `scale` applies rotation, mirroring, and pixel aspect ratio from `VideoFormat.geometry` and `video.rotate`, then fits the picture centered in the output. Every earlier step works on the stored, unrotated picture, as in mpv. See [Scaling](#scaling).

### Output color

`DisplayGraph` picks the drawable format and `OutputColor` of `DisplayPlan.Output` from the source color, `DisplayTarget.headroom`, and the presenter's `OutputCapability`: the color spaces and drawable formats it can hand to the compositor, and whether the compositor tone maps PQ and HLG. The presenter only applies the result. For `MetalLayerPresenter` (`OutputCapability.compositor`):

| Source | Tone mapping | `headroom` | Drawable | Color | `dynamicRange` | `toneMapping` |
| --- | --- | --- | --- | --- | --- | --- |
| SDR 8-bit | - | - | `bgra8Unorm` | Source | `standard` | `none` |
| SDR above 8 bits | - | - | `bgr10a2Unorm` | Source | `standard` | `none` |
| HDR (PQ, HLG) | Compositor | 1 (SDR display) | `rgb10a2Unorm` | Source | `standard` | `compositor` |
| HDR (PQ, HLG) | Compositor | > 1 | `rgb10a2Unorm` | Source | `extended` | `compositor` |
| HDR (PQ, HLG) | Graph | 1 | `bgr10a2Unorm` | Source primaries, sRGB | `standard` | `none` |
| HDR (PQ, HLG) | Graph | > 1 | `rgba16Float` | Extended linear Display P3 | `extended` | `none` |

Thumbnails use `OutputCapability.sdr`, which has only SDR color spaces and `bgra8Unorm`. HDR sources are tone mapped to SDR white by the graph.

- **Gamut and transfer function**: the drawable keeps the source's, and the compositor converts to the display, which saves a pass.
- **Following the headroom**: extended linear Display P3 is EDR's native format, with 1 as SDR white. When `DisplayPlan.followsHeadroom`, `RenderLoop` draws again whenever the current headroom changes, also while paused, without recompiling.
- **10-bit formats**: `rgb10a2Unorm` when the compositor tone maps, else `bgr10a2Unorm`; if the presenter supports only one, that one.
    - A drawable written by compute has no lossless compression (see [DisplayRuntime](#displayruntime)), and the compositor takes a slow path to tone map uncompressed `bgr10a2Unorm`. For 4K HDR10 60p in a 1280x720 pt window, `rgb10a2Unorm` cut WindowServer's GPU use from about 15% to 5% with the same memory (M4 Max).
    - Without tone mapping, both cost the same in a window. In full screen, only `bgr10a2Unorm` is scanned out directly; `rgb10a2Unorm` is still composited on the GPU (about 2% for 1080p24). See [Compositing](../benchmark.md#compositing).
- **EDR** costs power, so only an HDR source on a display with headroom turns it on. `DisplayTarget.headroom` is the most the display can reach and does not follow brightness; the current value is only in `VSyncTiming.headroom`. The plan records only `dynamicRange`, so moving between EDR displays rebuilds nothing.
- **HDR metadata** describes the drawable, not the source. The source's comes from `VideoFormat.hdr`: `FlowFFmpeg` reads the container first (MP4 `mdcv` and `clli`, Matroska), then the SEI in HEVC's hvcC. Color adjustment on PQ raises or lowers MaxCLL to the adjusted peak (at least 203 nits, the overlay's white) and makes MaxFALL unknown. HLG carries no static metadata.
- **What the compositor does**: it follows only the mastering peak, 1000 nits if there is none, and ignores MaxCLL. Highlights above the peak are compressed gradually. A peak above what the display can show darkens the whole picture (macOS 26, M4 Max XDR, headroom 16, measured with ScreenCaptureKit HDR capture).
- **Applying**: the core calls `Presenter.apply(plan.output)` on the main actor once the new pipeline is built. `MetalLayerPresenter` sets the layer's `drawableSize` (see [How window size affects scaling](#how-window-size-affects-scaling)), color space, pixel format, EDR metadata, and `toneMapMode` (`automatic` for the compositor, else `never`), and `contentsHeadroom` when the plan follows the headroom.

`OutputColorSpace.standard`, the combinations CoreGraphics and CoreVideo name:

| Primaries | Transfer function |
| --- | --- |
| BT.709, BT.2020, Display P3 (`smpte432`) | BT.709, sRGB, PQ, HLG |
| SMPTE C (`smpte170m`), BT.470BG | BT.709 |

`DisplayGraph` approximates the rest by a fixed table. If the presenter lacks the result, it tries BT.709 primaries (HDR) or the BT.709 curve (SDR), then the first color space with the same HDR transfer function, or any SDR one. A golden file (`color-approximation.json`) locks the results for `OutputCapability.compositor`.

- **Transfer function**: BT.601 and BT.2020 share the BT.709 curve. Everything except PQ, HLG, and sRGB becomes BT.709.
- **Primaries**: DCI-P3 becomes Display P3; SMPTE 240M and BT.470M become SMPTE C; EBU 3213 becomes BT.470BG; film and SMPTE 428 become BT.709.
- **Combinations**: SMPTE C or BT.470BG with PQ or HLG takes BT.709 primaries; with sRGB, the BT.709 curve.

### Hook points

Modules register nodes through `context.components` with the placement `.display(hook)`. At compile time, `FlowGraph` lists the built-in steps in hook order and inserts the nodes that bind at each hook. Order and names follow mpv; statistics and logs write them as below.

| Hook | Position | Texture the node reads |
| --- | --- | --- |
| `plane(luma)` | First, on the decoded plane | The decoded Y' plane (`PLANE0`); writes `LUMA` |
| `plane(chroma)` | After `plane(luma)` | The decoded CbCr plane (`PLANE1`); with three planes, Cb and Cr merged into one `CHROMA`, as in mpv; writes `CHROMA` |
| `plane-scaled(chroma)` | After chroma is upsampled to luma size | `CHROMA_SCALED`: Cb and Cr at luma size |
| `native` | After the planes are merged, before `yuvToRGB` | `NATIVE`: Y'CbCr at luma size |
| `main` | After `yuvToRGB` and `colorAdjust` | `MAIN`: non-linear R'G'B' at source size, or the previous node's output |
| `linear` | After `linearize`, in linear or sigmoid scaling light | `LINEAR`: display-linear RGB |
| `sigmoid` | After `sigmoidize`, in sigmoid scaling light | `SIGMOID` |
| `pre-kernel` | Right before scaling (mpv `PREKERNEL`) | `MAIN`, `LINEAR`, or `SIGMOID`, by scaling light; can be bound as `PREKERNEL` |
| `scale` (exclusive) | Replaces bilinear scaling | `MAIN`, `LINEAR`, or `SIGMOID`. The output, `SCALED`, must be `NodeContext.scaledSize` (the destination in stored orientation); the `scale` step then only rotates and places it 1:1. A sampler becomes the filter of the `scale` step |
| `post-kernel` | After `scale`, before `unsigmoidize` (mpv `POSTKERNEL`) | `SCALED` at output size with the letterbox, still in the scaling light; can be bound as `POSTKERNEL` |
| `scaled` | After `scale` and `unsigmoidize` | `SCALED` at output size with the letterbox; display-linear unless the scaling light is gamma |
| `tonemap` (exclusive) | Replaces `toneMap`; exists only when the graph tone maps | `SCALED`: display-linear RGB. `NodeContext.sourcePeak` and `targetPeak` are those of `toneMap` (`targetPeak` `nil`: follow each frame's headroom) |
| `output` | Before `overlay` | `OUTPUT` |
| `overlay` | After the built-in overlay | `OVERLAY` |
| `dither` (exclusive) | Replaces the built-in `dither`; exists only when `render.dither` asks for one. Last; writes the target | `OVERLAY` |

**Order and choice**

- Nodes run by hook. Within a hook, nodes that modules register come first, in preference order (module order, then registration order), then those of `render.display-nodes` in list order. One instance's nodes keep the order `make` returned, such as a user shader's passes.
- At an exclusive hook, the first node that binds replaces the fallback (bilinear, BT.2390, ordered dither), and the others are left out. An exclusive hook is a menu, not a list: `render.scale`, `render.tonemap`, and `render.dither` choose among the nodes modules register, and instance nodes there are left out. Each choice is an `ExclusiveHookChoice`.
- `render.scale` takes `bilinear` (default), `auto` (the first `scale` node that binds), or a node id, falling back to bilinear if the node does not exist or bind. The read-only `render.scalers` lists the ids. `scale` nodes are left out when there is nothing to scale (already `scaledSize`, no offset).

**Binding rules.** A node that breaks one is left out, with the reason in `Compiled.skipped`:

- It is a `ShaderNode` of the active `DisplayRuntime`.
- Its `colorSpace` matches the hook, or is unspecified:

    | Hooks | Color space |
    | --- | --- |
    | `plane`, `plane-scaled`, `native` | `yCbCr` |
    | `linear`, `tonemap`; `scaled` unless the scaling light is gamma; `pre-kernel`, `scale`, and `post-kernel` in linear light | `linearRGB` |
    | `sigmoid`; `pre-kernel`, `scale`, and `post-kernel` in sigmoid light | Only unspecified |
    | The rest | `nonlinearRGB` |
- `configure` does not throw, and its output and scratch textures have a size.
- A pointwise node keeps the size and offset. After `scale`, every node keeps the output size with no offset.
- The output format has the channels of the picture at the hook: 1 for luma, 2 for chroma, else 3. Otherwise later steps would read 0 (such as `writes r16Float, but the picture at main has 3 channels`).
- A sampler runs from `main` on. It has no scratch textures, binds and saves nothing, and at `scale` its output has no offset.

**Planes**

- Plane hooks name a plane (`.display(.plane(.luma))`). Decoded layouts have only luma and chroma, so nodes at `alpha`, `rgb`, or `xyz` are left out, as are chroma nodes on luma-only frames. `plane-scaled` exists only for chroma. When the source is R'G'B' (identity matrix), every node at `plane`, `plane-scaled`, and `native` is left out.
- Nodes read and write normalized code values. For decoded planes, the runtime gives a multiplier (mpv `HOOKED_mul`, `Metal4NodePass.inputMultiplier`).
- Chroma is upsampled to the luma size after `plane(luma)`, and not at all if it is already that size (such as after KrigBilateral). Sampling uses the offsets of both textures, and the `TextureTransform` of `CHROMA` includes the chroma location, as in libplacebo. A node may therefore move chroma, as `//!OFFSET ALIGN` does. `main` takes the size and offset of luma or `NATIVE`, so if a node doubled luma, `scale` handles only the rest.
- Planes are merged in a pass of their own only when a node hooks or binds `CHROMA_SCALED` or `NATIVE`, or `CHROMA` with three planes.

**`configure`**

- The input is the previous step's `NodeSpec`; `NodeContext.bindings` has the specs of bound textures. Decoded planes appear as `r16Float` (luma) and `rg16Float` (chroma).
- `NodeContext.nativeSize` gives the size of `NATIVE` without binding it, which saves the merge pass. It is the size of the Display Graph's source, or what an earlier node at `plane(luma)` or `native` resized it to. The original size is in each frame's `FlowFrameInfo.size`.
- The output's `TextureTransform` goes into the texture table, and the `scale` step that reads the texture compensates for it.

**Samplers.** A `ShaderNode` normally runs alone in a pass. One with `NodeDescriptor.isSampler` is instead the fetch of a pass: it reads the texture at its hook, and the steps after it join the same pass, so its output is never written to a texture. At `scale` it samples at output coordinates, with rotation and placement included. This saves writing and reading back `SCALED`, about 133 MB per frame when scaling up to 4K. At other hooks it samples 1:1.

**Changes during playback**

- When nodes are registered, unregistered, or remade, `DisplayBinding.setNodes` recompiles without a reload. Different nodes (by identity and order) get a new pipeline even for an equal plan, after being prepared; the old pipeline keeps drawing. If only their entries or bypass changed and the plan and its nodes are the same, no pipeline is made.
- A node lists the Properties it reads in `NodeDescriptor.properties`. Their values reach `configure` through `NodeContext.properties`, and a change recompiles. What `encode` reads belongs in `NodeTextures.state`: the runtime keeps it with the pipeline until the GPU has finished its frames, so an old pipeline never sees new values and nodes need no atomics. Changed values make a new pipeline even for an equal plan (pipeline states come from the cache), so a paused frame is redrawn with them too (PIPE-04).
- If the runtime rejects a plan with nodes, the plan without them is used, and each node's reason is `pipeline failed: ...`. Reasons are logged and listed in `PlayerStatistics.nodes` (see [Statistics](player-api.md#statistics)).

Thumbnails use no nodes.

### Compilation

The path is `DisplayBinding` -> `DisplayCompiler.compile` -> `DisplayGraph.compile` -> `DisplayConnection.makePipeline`. `DisplayGraphInput` combines the source's `StreamSpec`, `RenderOptions` (`video.rotate`, color adjustments, `render.*`; shared with thumbnails), and the `DisplayTarget`. The result has the plan, the nodes and their states, and a `DisplayCost` (passes, peak texture bytes, bytes read and written per frame). The cost stays out of the plan, so runtimes do not see it.

```mermaid
flowchart TD
    subgraph Input["DisplayGraphInput"]
        Src0["StreamSpec<br/>size / color / hdr / geometry<br/>+ VideoDecoder.outputFormat"]
        Opt["RenderOptions<br/>video.rotate / brightness / contrast /<br/>saturation / gamma / render.*"]
        Tgt["Presenter.target<br/>size / headroom / capability"]
        Ovl["overlay<br/>(subtitle track at bind, DisplayBinding.setOverlays)"]
    end

    Input --> Compile["DisplayGraph.compile"]
    Compile -->|"no size yet (emptyOutput)"| Nil["No pipeline made<br/>the existing one stays, if any"]
    Compile --> Resolve["Resolve color<br/>approximate<br/>rotate geometry<br/>letterbox<br/>pick the output"]
    Compile --> Steps["StepBuilder<br/>steps and hook markers"]
    Steps --> Split["PassSplitter.split"]
    Split --> Plan["DisplayPlan<br/>source / output / geometry<br/>passes / textures / writesOutput"]
    Resolve --> Plan
    Plan --> Cost["DisplayCost<br/>(core only)"]

    Plan -->|"skipped if unchanged"| Ready{"isPipelinePrepared"}
    Ready -->|"no: needsPreparation"| Prepare["preparePipeline in the background<br/>Metal4Context compiles pipeline states<br/>the old pipeline keeps drawing"]
    Prepare -->|"then compile again from the latest state"| Input
    Ready -->|"yes"| Runtime["Metal4DisplayConnection.makePipeline"]
    Runtime --> VDP["Metal4DisplayPipeline, DisplayEncoder"]
    VDP --> PSO["Cached compute pipeline states<br/>(independent of the drawable format)"]
    VDP --> Pool["PassMemoryPool (more than one pass)<br/>reuses or makes the heap and uniforms"]
    VDP -->|"on success"| Apply["Presenter.apply(plan.output)"]
    Apply -->|"Render thread: loop.setPipeline"| RL["RenderLoop"]
```

What recompiles the graph:

```mermaid
flowchart LR
    Resize["Window size / scale / display (EDR headroom)"] --> TC["PresenterClient.displayTargetDidChange"]
    TC -->|"PresenterBridge<br/>Task @MainActor"| Re["DisplayBinding.recompile"]
    VR["video.rotate, color adjustments,<br/>render.*, Properties nodes read"] --> Re
    Sub["DisplayBinding.setOverlays<br/>(overlay queue attached or removed)"] --> Make
    Src["DisplayBinding.setSource<br/>(frames of another format)"] --> Make
    Nodes["DisplayBinding.setNodes"] --> Re
    Load["load: called once the binding is held<br/>(see Setup)"] --> Re
    Re --> Rate{"FramePacing gives<br/>another FrameRateRange"}
    Rate -->|"yes"| Pref["Flow.Render: setFrameRateRange"]
    Re --> Make["DisplayCompiler.compile"]
    Make -->|"new plan"| Set["setPipeline + requestRedraw<br/>OverlayTarget to subtitles"]
    Make -->|"not prepared"| Prep["preparePipeline in the background (one at a time)"]
    Prep -->|"then"| Make
    Make -->|"same plan, or no size"| Skip["Nothing rebuilt"]
```

An equal plan with the same nodes and values makes no pipeline. Color adjustment values are in the plan, so holding an adjustment key replaces the pipeline each time, but never compiles shaders.

**Preparation**: the main actor never compiles pipeline states. If a candidate plan is not prepared, the binding has the runtime prepare it in the background, then compiles again from the latest state. `Presenter.apply` and the new `OverlayTarget` also wait for the new pipeline.

- One preparation at a time. Changes meanwhile are picked up by the compile after it; plans they replaced are neither prepared nor applied. Pipeline states do not depend on output size, so a window resize during it needs no other preparation.
- Each candidate is prepared at most once before a pipeline is built. If the runtime still reports it unprepared, `makePipeline` is called anyway and throws the error.
- A load waits for the preparation before its first pipeline. After prewarming, the Minimal plan needs none. If the load was replaced or stopped meanwhile, it throws `CancellationError` and applies nothing.
- `unbind` cancels the preparation. Compiles already running finish and only fill the cache.
- Signposts under `Make`: `display pipeline`, `prepare display pipeline`, and `pipeline state`.

**Candidate plans**: `DisplayCompiler` tries these in order and takes the first the runtime accepts, or that needs no new pipeline:

1. With the overlay (if a queue is attached) and the nodes.
2. If the runtime rejects it and it has nodes, without the nodes.
3. Only while no pipeline exists: without the overlay, again with nodes first. Later, the existing pipeline stays instead.

If all fail, the last error fails the load; after the load, it is only logged and the current pipeline stays.

`makePipeline` throws only for what the runtime cannot run. `FlowMetal` rejects an `OutputColor` that `LayerFormat` has no color space for, nodes that are not `Metal4ShaderNode` or `Metal4SamplerNode`, and nodes whose `prepare` fails. A plan that breaks an invariant is a bug in the core, so the runtime stops on a `precondition` rather than hiding it behind another candidate.

**Bypassing slow nodes** (PIPE-09): on each playback poll (`positionInterval`, 0.25 s), the core reads `passTimes(for:)`. A node whose `recentMinimum` is over the time a frame shows, meaning each of the latest 8 timed frames was, is left out of the plan. Playback goes on, and the node is retried later.

- **Limit**: the longer of the refresh interval and the frame duration at the playback speed, such as 41.7 ms for 24p at 120 Hz. At an unknown frame rate nothing is bypassed.
- **Scope**: an instance may spread its time over many passes, so their `recentMinimum`s are summed, and all its nodes are bypassed together, since they depend on each other. Nodes that modules register are judged pass by pass. A sampler is judged by its whole pass, built-in steps included.
- **Reason**: `NodeStatus.bypassReason`, such as `user-shader.x.glsl took at least 52.1 ms of GPU time per frame over its 9 passes, over the 41.7 ms a frame shows; runs again after 30 s of playback`. It is logged and shown on the Processing page, in the statistics OSD, and in MCP `statistics`.
- **Retry**: slowness is often temporary. When macOS lowers the GPU clock for heat or sustained CPU load, the same work can take 4 to 10 times as long (Anime4K mode A, HQ, at 1080p on M4 Max went from 6.8 ms to 30-66 ms). A node runs again after 30 s of playback. Each failure doubles the delay, up to 8 minutes; it starts over once the node has run well for 8 minutes.
    - Only time spent playing and drawing new frames counts, not pauses, seeks, hidden windows, or waiting for data.
    - Between 1 and 10 seconds into a retry, two timed frames averaging over twice the limit are enough to bypass it again. A failed retry usually lasts 1 to 2 seconds, with at most about 30 slow frames. A node that is always too slow is retried at most 18 times in a two-hour 24p film, under 0.35% of its frames.
    - Nodes are retried one at a time: the next starts once the previous one has run for 10 seconds or was bypassed again.
- **Immediate retry**: replacing a node, changing its arguments, or changing a Property it reads clears its record, together with the rest of its instance. A new file clears all records.

### Pass splitting

Reading and writing textures between passes is the main cost: at 4K, each extra `rgba16Float` pass adds about 133 MB of traffic. So `PassSplitter` merges steps into as few passes as it can.

A pass of built-in steps is a `FusedPass`, whose fields the kernel runs in a fixed order, each at most once: fetch, `scale`, `linearize`, `sigmoidize`, `unsigmoidize`, `delinearize`, `toneMap`, `encode`, `overlay`, `dither`. The fetch reads the source planes (with `chromaUpsample`, `yuvToRGB`, `colorAdjust`), a texture, or a texture through a sampler node. An invalid order cannot be expressed.

- A step joins the current pass if its field is free and comes after every field already set; the value stays in a register. Otherwise the pass ends, writes a texture, and a new pass begins.
- A fetch only starts a pass. A sampler, or a `scale` with one as its filter, starts a pass that reads the previous pass's texture; later steps join it. A bilinear `scale` after a sampler starts another pass.
- Bilinear `scale` samples the fetch at output coordinates, as libplacebo does. Interpolating before the non-linear fetch steps is an accepted approximation. Without nodes, the whole pipeline is one pass. In a scaling light other than gamma, `scale` comes after `linearize`, so it starts a new pass.
- A `ShaderNode` that is not a sampler is a `NodePass`, split on both sides.
- A pass that merges planes does nothing else. The source fetch reads the decoded planes (`source`), or the textures that replaced them (`sourceTextures`).
- A texture that a later node binds must be written, so the pass ends there. Without bindings there is no split.

```mermaid
flowchart TD
    S["Next step"] --> N{"Node that is not a sampler"}
    N -->|"yes"| Own["End the pass<br/>one NodePass of its own"]
    N -->|"no"| F{"The current pass is fused, and the<br/>field is free and after those set"}
    F -->|"yes"| J["Join the current pass"]
    F -->|"no"| Cut["End the pass<br/>the new one fetches its texture"]
```

**`DisplayPlan.writesOutput`** ([ADR 25](../architecture.md#decisions)): with an `overlay` step and more than one pass, the overlay's pass also writes the picture before the overlay to `OUTPUT`. When only the overlay changes, `DisplayPlan.redrawPasses` run instead of the whole plan: that pass's `overlay` and `dither`, reading `OUTPUT`, and the passes after it. With a single pass, drawing again from the source costs less bandwidth than writing and reading `OUTPUT`, so it is false. `OUTPUT` is `rgb10a2Unorm` when the overlay's pass writes a `bgra8Unorm` drawable, which costs half of `rgba16Float` (33 instead of 66 MB at 4K) and differs from a full draw by at most 1 LSB. Otherwise it is `rgba16Float`.

Examples, from `Packages/Core/Tests/Kernel/FlowGraphTests/Golden`:

| Golden plan | Passes |
| --- | --- |
| `nv12-down2-3x-r90.json` (below) | 1: everything in one pass |
| `nv12-scale-up2x-r0.json`: 1080p to 4K with a scale node, sigmoid | 3: source -> `linearize` -> `sigmoidize` writes `SIGMOID`; the node writes `SCALED`; `scale` (1:1) -> `unsigmoidize` -> `delinearize` -> `dither` writes the target |
| `nv12-sampler-up2x-r0.json`: the same with a sampler | 2: the second fetches through the sampler, then `scale` -> `unsigmoidize` -> `delinearize` -> `dither` |
| `p010-pq-scale-down2-3x-r0.json`: PQ scaled down | 3, in gamma, without light steps |

`nv12-down2-3x-r90.json` is 1920x1080 NV12, rotated by 90 degrees, into 720x1280 `bgra8Unorm`:

```mermaid
flowchart LR
    src["source<br/>1920x1080 nv12<br/>bt709 limited, chroma left"] --> p0["pass 0<br/>chromaUpsample -> yuvToRGB -> scale"]
    p0 --> out["target 720x1280 bgra8Unorm<br/>destination (0,0,720,1280)"]
    cost["DisplayCost<br/>passCount 1<br/>textureBytesPeak 0<br/>read 3,110,400 B<br/>write 3,686,400 B"]:::note

    classDef note fill:#f6f6f6,color:#555
```

### Texture table

Textures between passes are listed by name in `DisplayPlan.textures` (name, size, format, offset), with mpv's names for the hooks.

- **Input and output**: a fused pass fetches the source planes or one named texture, and a `NodePass` reads one named texture. A pass may read what any earlier pass wrote. A node with `readsInput` false reads only its bindings. The runtime still passes the input, but its memory may already hold another texture, so the node must not bind it.
- **Names**: a pass's texture is named after the last hook the picture reached. `pre-kernel`, `scale`, `post-kernel`, and `dither` keep the earlier name; at `tonemap` it is `SCALED`. What replaces `scale` writes `SCALED`, and what replaces `tonemap` writes `OUTPUT`. Plane nodes and merges write `LUMA`, `CHROMA`, `CHROMA_SCALED`, and `NATIVE`. Each name is written once; repeats get a number (`MAIN2`). `OUTPUT` is reserved for `writesOutput`, so the table starts at `OUTPUT2`.
- **Binding** (mpv `BIND`): `NodeDescriptor.bindings` names textures to read besides the input: a hook's latest picture (`LUMA`, `CHROMA`, `CHROMA_SCALED`, `NATIVE`, `MAIN`, `LINEAR`, `SIGMOID`, `PREKERNEL`, `POSTKERNEL`, `SCALED`, `OUTPUT`), or a saved texture. Saved names resolve in the node's own scope first (its instance, or the module that registered it), then to the latest saved by any node, for mpv's `//!BIND` across files. An unavailable name leaves the node out. A decoded plane that was not merged is bound directly, without a pass.
- **Saving** (mpv `SAVE`): `NodeDescriptor.savedTexture` saves the output under a name and leaves the picture at the hook unchanged; its size and format are free. Nodes at exclusive hooks cannot save, and decoded plane names cannot be used. Even under a hook's name it does not replace the picture. mpv's `//!SAVE` of the hooked texture does, so a frontend must turn that case into a node that does not save. If a saving node ends the plan, one more pass writes the picture to the target.
- **Formats**: built-in steps write `rgba16Float`; a merge of chroma alone writes `rg16Float`. Nodes write the format of their `NodeSpec`: 4K luma takes 16.6 MB as `r16Float` and 66 MB as `rgba16Float`, with bandwidth in proportion. A missing channel reads as 0 and a missing alpha as 1. User shaders always write `rgba16Float`, because, as in libplacebo, later passes can read all four channels `hook()` returned.
- **Scratch**: textures a node needs within its pass come from `NodeTextures.scratch`. They have no name, live only for that pass, and are undefined when it starts, so nodes need not allocate by size themselves.
- **Lifetime**: from the pass that writes a texture to the last that reads it (`DisplayPlan.lifetime(of:)`). Textures whose lifetimes do not overlap may share memory. `DisplayCost.textureBytesPeak` is the largest sum alive during one pass, scratch included. Bytes read per frame count each reading pass, scratch excluded.

### DisplayRuntime

`Metal4DisplayRuntime` (`FlowMetal`):

- **Pairing**: it accepts `FlowMetal`'s presenters. `connect` makes a `Metal4DisplayConnection`, which owns the `FrameSubmitter` (command queue, frame slots, `MTLSharedEvent`, argument table, uniform ring), the texture caches and their residency set, and the pass memory. It accepts every `VideoPixelFormat` and runs every built-in step.
- **Compute only** ([ADR 17](../architecture.md#decisions)): the driver allocates GPU context by the encoder kinds a process uses (M4 Max: compute 160 MB, render 224 MB, both about 290 MB). The kernel writes the drawable directly, so `framebufferOnly` is `false`. The cost is that the drawable loses lossless compression (its IOSurface goes from `&BGA` to `BGRA`), so WindowServer reads more. No public API avoids this: a blit cannot write a `framebufferOnly` drawable, and compressed IOSurfaces that compute can write cannot be made. HDR avoids the slow tone mapping path through `rgb10a2Unorm` (see [Output color](#output-color)).
- **Kernel**: every `FusedPass` runs `flow_display`, specialized by function constants (`FLOW_FC_*` in `ShaderABI.h`, set by `KernelVariant`). Values such as chroma location, adjustment amounts, and the headroom's target peak are uniforms, so they need no variant. A variant can write any drawable format.
- **Encoding**: drawables and thumbnails (`Metal4ImageRenderer`) both encode through `DisplayEncoder`. A single-pass plan is the same path without barriers and pass memory.
- **Submission**: one command buffer per frame, with at most 3 frames in flight. When the slots are full the frame is skipped, never waited for. Command allocators and buffers are reused; after `PassMemory` leaves the queue each slot takes a new command buffer, because under shader validation a reused one remembers freed heaps and crashes Metal.

**Nodes**

- `Metal4ShaderNode`: `prepare(device:)` checks that the node runs on the device. It may be called from several threads at once (never Render), so nodes cache their state thread-safely. `encode(_:pass:)` runs on the Render thread, once per frame, and must not block or allocate.
- `Metal4NodePass` holds this plan's `state`, the input, output, bindings (each with offset and multiplier), scratch textures, and a uniform region for this frame alone, so writing constants never touches a frame the GPU still reads. A node places barriers between its own dispatches, and before dispatches that share its own resources with other passes (such as storage in [UserShaders](modules.md#usershaders)).
- `Metal4Context` remembers prepared nodes by identity. A new instance with the same type and id, such as after a module is enabled again, is prepared again.
- A node's own `residencySet` joins each frame's command buffer.
- `InvertNode` (1 - R'G'B'), used by tests and benchmarks, is the smallest example.
- `Metal4SamplerNode` does not dispatch. `prepare` returns its function, which has the signature of `flow_sample` in `FlowShader.h` and any name, and is linked statically into the pass's `flow_display`. The kernel calls it once per output pixel, with the normalized input position (rotation and offset applied at `scale`) and the input texels per output pixel. `encode(uniforms:headroom:state:)` writes its uniforms each frame. Pipelines are cached by `functionKey` (the type and id by default), so equal keys must mean equal functions, and `setQuality` must not change them.

**Several passes**

- **Barriers**: all passes go into one compute encoder. A pass waits only if it reads memory written since the last barrier, or writes memory read or written since then; other passes run in parallel. Memory is compared as heap ranges, so aliased textures count. The encoder also starts with a barrier on the previous frame, because frames share the textures. Timed frames wait before every pass.
- **Pass memory**: a `PassMemory` is one placement heap for the texture table, scratch textures, and `OUTPUT`, plus a uniform region for each pass and frame in flight. The connection's pipelines share it. A plan reuses it while it fits and is at most twice what the plan needs, so window resizes and adjustments seldom allocate. A single-pass plan releases it.
- **Releasing**: each frame's slot holds the resources, nodes, and states until the GPU finishes, so releasing a pipeline on the Render thread never frees memory in use. Memory joins the queue's residency before its first frame and leaves after its last, so frames allocate no more than with one pass.
- **Overlay redraw**: with `writesOutput`, a new overlay on the same frame (same buffer, PTS, and generation) runs only `redrawPasses`, counted in `DisplayCounters.framesRedrawn`. A new pipeline always runs every pass first.

**Releasing when idle**: `releaseIdleResources` waits up to 1 second for the GPU, then drops the held frames, both texture caches, and the pass memory. Cached textures retain their IOSurfaces, so without this a released decoder's pool would stay in memory (eight 4K 10-bit surfaces, about 190 MB, attributed to `VTDecoderXPCService`).

**Pipeline cache**

- `Metal4Context.prewarm` compiles 12 pipeline states in the background when the module activates: two planes x three matrices x two ranges x 8 or 10 bits. That covers what the Minimal plan needs for two-plane video. It takes about 60 ms without a system shader cache (115 ms one by one, M4 Max). Everything else (tone mapping, adjustments, overlays, other plane layouts, the identity matrix, 12 and 16 bits) is compiled when a plan first needs it, to keep activation cheap.
- `isPipelinePrepared` and the encoder derive the variants from the same function, so they cannot disagree. A plan the runtime cannot run counts as prepared, so that `makePipeline` throws at once.
- A variant's first compile takes about 7-40 ms, then about 0.1 ms from the system shader cache. `makePipeline` on the main actor then takes under about 0.1 ms (M4 Max).
- Compiles run on GCD threads through `Metal4Compile` with the synchronous `MTL4Compiler` API, not on the cooperative pool. The `completionHandler:` API crashes in `MTLHashKey::getHashTools` when the app is launched through LaunchServices (macOS 26). Concurrent requests for one variant share a compile.

**Timing**

- GPU time and errors come only from the `MTL4CommitFeedback` of a commit. A handler costs the Render thread 5 allocations per commit, so `GPUTimingSampler` measures one frame in 16. It measures every frame when the presenter reports display from completions (`OffscreenPresenter`), for 2 seconds after `statistics` was read, and after a failed frame until one succeeds.
- `DisplayCounters` GPU time and `gpuErrors` therefore cover measured frames only. A persistent error shows within 16 frames; a single failed frame may be missed.
- Plans with nodes also time each pass, through timestamps in a `MTL4CounterHeap` resolved on the CPU, one frame at a time. That covers one frame in 16, every frame for 2 seconds after `statistics` was read, a pipeline's first frame, and the frames after one whose passes together took longer than it shows, until one does not or 8 in a row did. A slow node is thus known within a few frames.
- Timing the passes costs the Render thread 3 allocations and about 27K instructions per timed frame (M4 Max, Micro `Metal4DisplayPipeline.render.node.timed` against `render.node`), and averages about 0.5 allocations and 8.5K instructions per frame while nobody reads statistics. GPU time does not change measurably.

## Setup

```mermaid
sequenceDiagram
    participant App as FlowMac (Main)
    participant S as PlayerSession (Main)
    participant D as DisplayOutput, DisplayBinding (Main)
    participant P as MetalLayerPresenter
    participant R as Flow.Render
    participant B as MediaPipelineBuilder.build (background)

    App->>App: FlowApp.init: AppModel.activateModules -> FlowPlayer<br/>(modules activate and prewarm in the background)
    App->>App: AppModel.init: FlowPlayer.makeVideoView -> MetalVideoView (CAMetalLayer)
    App->>S: attach(view) (before the window exists, Task.immediate)
    S->>D: DisplayOutput.attach
    D->>R: RenderThread.start()
    D->>P: MetalLayerPresenterFactory.make<br/>layer: bgra8, framebufferOnly = false, BT.709
    D->>D: Metal4DisplayRuntime.accepts -> connect<br/>Metal4DisplayConnection: layer.device, FrameSubmitter
    App->>App: VideoSurface.makeNSView puts the view in the window
    P->>P: view enters the window -> geometryDidChange -> target.size
    App->>S: load(LoadRequest(url)) (Task.immediate)
    S->>D: DisplayOutput.prepare -> DisplayRoute (pairs again if components changed)
    S->>B: MediaSource -> Demuxer -> VTVideoDecoder (outputFormat in acceptedPixelFormats), AudioOutput, AudioDecoder
    B->>B: holds the clock at the start position, starts the demux and decode threads
    S->>D: DisplayOutput.bind(route) -> DisplayBinding, RenderLoop<br/>DisplayCompiler.compile (with the overlay if a subtitle track plays)
    opt plan not prepared (such as with an overlay, or prewarm not finished)
        D->>D: await preparePipeline in the background, then compile again
    end
    D->>D: DisplayConnection.makePipeline
    D->>P: Presenter.apply(plan.output): drawable size, pixel format, color space, EDR
    D->>R: bridge.loop = loop, setPipeline, setOverlays, setFrameRateRange, activate -> startVSync
    S->>D: recompileDisplay() once the binding is held
    S->>S: publish video.display-size<br/>= VideoFormat.geometry + video.rotate
    S-->>App: observe video.display-size -> window.fit(video:)
    S-->>App: fileLoaded
    S->>S: play() unless playback.paused
```

- A `load` that starts during an attach waits for it, so video is not lost for want of a presenter. The app only has to start the attach before the load (`Task.immediate`).
- While `target.size` is 0 (before layout), no pipeline is made; the first layout recompiles.
- While `bind` waits for a preparation, the main actor stays free, for example to make the window.
- Target changes during `bind` find no binding yet, so `load` calls `recompileDisplay()` once it holds the binding. An equal plan rebuilds nothing.
- `Presenter.apply` does not change `target`, so it never triggers another compile.
- The window size comes from `video.display-size`, not the plan, so it is known before the first layout.

## Per-frame data flow

Defaults are in `EngineConfiguration`: `videoFrameHighWater` 5 (low water 2), `packetReadahead` 64 (low water 32) of 1024 `PacketQueue` slots per track, and 0.5 s of audio (low water 0.25 s). The `FrameQueue` has 64 slots with the defaults (see [Frame budget](engine.md#frame-budget)). After reaching a high water, a thread waits for the low water and refills in one batch (see [Batched wakeups](engine.md#batched-wakeups)).

```mermaid
flowchart TD
    subgraph Demux["Flow.Demux"]
        D1["FFmpegDemuxer reads packets"] --> D2["PacketQueue (SPSC)<br/>filled to the read-ahead (64)"]
    end
    subgraph Decode["Flow.VideoDecode"]
        V1["pop a packet<br/>(refilling from low water (2)<br/>until queued + in flight reach high water (5))"] --> V2["VTDecompressionSessionDecodeFrame<br/>(asynchronous)"]
        V3["EOF: drain -> FrameReorder.finish<br/>pushes the rest on this thread"]
    end
    subgraph VT["VideoToolbox callback"]
        C1["CVPixelBuffer (IOSurface)"] --> C2["FrameReorder: orders by POC"]
        C2 --> C3["VideoFrameSink.push<br/>drops old generations<br/>SeekLandingFilter holds a candidate"]
        C3 --> C4["FrameQueueWriter -> FrameQueue.push (SPSC)<br/>the first frame publishes videoReady"]
    end
    subgraph Render["Flow.Render (each vsync)"]
        R1["CAMetalDisplayLink.Update<br/>gives the drawable"] --> R2["PresenterBridge -> RenderLoop.vsync<br/>DisplayTimebase: t = clock(presentationTime + latency)"]
        R2 --> R3["FrameScheduler -> FrameSelector.select<br/>newest frame due at t, margin = interval / 4"]
        R3 -->|"frame, overlay, or plan changed"| R4["Metal4DisplayPipeline.render"]
        R3 -->|"unchanged"| R9["draws nothing, the picture stays"]
    end
    D2 --> V1
    V2 --> C1
    V3 --> C3
    C4 --> R3
    R3 -.->|"queue at low water: wakes decode"| V1
    C2 -.->|"fewer frames in flight, or old generation dropped: wakes decode"| V1
    V1 -.->|"packets at low water: wakes demux"| D1
    D2 -.->|"queue no longer empty: wakes decode"| V1
    R4 --> G["GPU: Display.metal"]
    G --> Comp["System compositor"]
    Comp -->|"presentedHandler"| L["PresentationLog -> PresenterBridge.frameDidPresent<br/>(only if presentedTime > 0)<br/>PresentationLatencyEstimator: exponential average (1/8)"]
    L -.->|"feeds the next t"| R2
```

### `Metal4DisplayPipeline.render`

Every skipped frame is counted. A source the pipeline cannot draw returns `rejected`; every other skip returns `deferred`, and `RenderLoop` draws again at the next vsync.

1. **Drawable**: skipped if there is none, or if its size or format is not that of `plan.output`, because the next plan was already applied but its pipeline has not arrived (see [How window size affects scaling](#how-window-size-affects-scaling)).
2. **Slot**: skipped if all 3 are in flight.
3. **Source textures**: `SurfaceTextureCache` looks up the IOSurface by ID (least recently used first out) and checks that it is the same surface. A miss wraps each plane in an `MTLTexture`, without copying. Metal 4 does not retain resources, so the slot holds the `CVPixelBuffer` until the GPU finishes. A buffer without an IOSurface, or in another format, is `rejected`. Textures that are not views of the frame's surface count in `DisplayCounters.surfaceMismatches` (see [Zero-copy](../benchmark.md#zero-copy)).
4. **Overlay**: if the plan has an `overlay` step, its BGRA IOSurface is wrapped the same way. On frames without an overlay, cached overlay textures unused for 256 frames are released, so the surfaces go back to the subtitle renderer once subtitles are off.
5. **Encoding**: `DisplayEncoder` writes the slot's uniforms, sets the argument table, and dispatches one thread per output pixel; pixels outside the destination become black. Coordinates other than the destination are normalized, and most constants are computed when the pipeline is made.
6. **Presentation record**: `PresentationLog` maps the drawable to the frame, and a presented handler is added.
7. **Commit**: residency -> `waitForDrawable` -> commit -> `signalDrawable` -> `signalEvent` -> `present()`.

### Shader

The fused kernel (`Modules/Metal/Shaders/Display.metal`) runs the fields of a `FusedPass` in order:

```mermaid
flowchart LR
    U["DisplayUniforms<br/>destination, coordinate transforms,<br/>constants of the steps"] --> F["flow_display (kernel)<br/>luma and chroma coordinates<br/>black outside the destination"]
    F --> S1["Bilinear sampling by PLANES<br/>two planes: plane0.r, plane1.rg<br/>three planes: plane0.r, plane1.r, plane2.r<br/>luma alone: plane0.r, neutral CbCr<br/>= chromaUpsample + scale"]
    S1 --> S2["dequantize(code scale, bitDepth, range)<br/>ycbcrToRGB(matrix)<br/>= yuvToRGB"]
    S2 --> A["adjustColor, adjustHDRColor (ADJUST)<br/>= colorAdjust"]
    A --> LI["linearize, sigmoidize, unsigmoidize, delinearize<br/>= scaling light"]
    LI --> T["toneMap -> encode (TONE_MAP, ENCODE)"]
    T --> B["blendOverlay (OVERLAY)<br/>OverlayUniforms: rect, primaries, HDR white<br/>= overlay"]
    B --> DI["orderedDither (DITHER)<br/>= dither"]
    DI --> O["target.write"]
    FC["function constants FLOW_FC_*"] -.-> F
```

A pass after the first reads one texture instead of the planes (`FLOW_FC_INPUT`), or calls the sampler node's `flow_sample` (`FLOW_FC_SAMPLER`). A merge pass writes the sampled code values without converting them (`FLOW_FC_MERGE`).

### Idle and stalls

- **Stopping vsync**: at the end of each vsync, the loop checks that nothing is pending (a redraw, a clock write to retry, a frame step) and nothing is left to draw. While paused it then stops vsync. While playing it stops only once the video has drained: every frame was queued, the queue is empty, and the last frame was shown for its duration. A `deferred` render leaves a redraw pending, so it is retried also while paused.
- **Overlays while paused**: when the Subtitle thread writes a due overlay, `RunLoopWakeup` restarts vsync for one frame (see [Overlay queue](subtitles.md#overlay-queue)).
- **Stalled vsync**, such as when the window is covered: a fallback timer calls `RenderLoop.catchUp`, which takes due frames by the clock without drawing them, so the decoder does not get stuck at its high water. These frames count as hidden (`framesHidden`), not dropped (`framesDropped`). The timer is off while paused with a frame already chosen and no step pending, and once the video has drained.

## Scaling

No scale factor appears in the code. The size of `destination` alone decides the scaling:

- The drawable always has the size `plan.output.size`. The kernel maps each pixel center to (u, v) inside `plan.geometry.destination` and writes black outside it (the letterbox).
- It samples the source at the matching normalized coordinates with a linear filter.

`DisplayGraph.compile` computes the destination:

```text
displaySize = geometry.rotated(by: video.rotate).displaySize(for: source.size)  // geometry = StreamSpec.geometry
destination = letterbox(displaySize, in: outputSize)   // keeps the ratio, centered; size rounded, origin truncated
outputSize  = Presenter.target.size                    // the view's pixels; the drawable takes this size with the plan
```

### How window size affects scaling

The drawable's size follows the plan only ([ADR 18](../architecture.md#decisions)). Resizing the view updates just `target`. `Presenter.apply` sets `layer.drawableSize` with the new plan, and a pipeline draws only into a drawable of its plan's size and format.

```mermaid
sequenceDiagram
    participant W as NSWindow
    participant V as MetalVideoView (Main)
    participant P as MetalLayerPresenter (Main)
    participant B as PresenterBridge
    participant S as DisplayBinding (Main)
    participant R as RenderLoop (Flow.Render)
    participant G as GPU

    W->>V: window resize, fit(video:), full screen<br/>-> setFrameSize, layout
    Note over V: Also on a new backing scale or display
    V->>V: geometryDidChange<br/>pixels = convertToBacking(bounds), rounded
    V->>P: viewGeometryDidChange(pixelSize, scale, screen)
    P->>P: layer.contentsScale = scale<br/>updates target (size, refreshRateRange, headroom)
    Note over V: Until a new drawable is drawn, Core Animation shows the last frame scaled to fit
    alt target changed
        P->>B: displayTargetDidChange()
        B->>S: Task @MainActor { recompile }
        opt FramePacing gives another FrameRateRange
            S->>R: setFrameRateRange(range)
        end
        S->>S: DisplayGraph.compile -> letterbox -> new destination
        alt same plan (such as only another refresh rate)
            S->>S: rebuilds nothing
        else another plan
            S->>S: Metal4DisplayConnection.makePipeline<br/>pipeline states from the cache
            S->>P: apply(plan.output): layer.drawableSize = output.size
            S->>R: setPipeline(new), requestRedraw()
        end
    end
    R->>R: next vsync (requestRedraw restarts it while paused)
    R->>G: render: draws only if the drawable matches plan.output, else deferred to the next vsync
```

- **No stretching**: `apply` runs on the main thread, and the new pipeline reaches the Render thread separately. In between, the old pipeline may get a drawable of the new size or format; it skips it and returns `deferred`.
- **The gap**: for the frame or two before the new drawable is on screen, Core Animation fits the old one into the new bounds (`layerContentsPlacement = .scaleProportionallyToFit`). The picture is never distorted; if the ratio changed, its size is off for those frames.
- **Paused**: `requestRedraw` restarts vsync and draws the current frame with the new plan.
- **Before the first plan**, `drawableSize` is 0 or the view size that priming set (see [Threads and components](#threads-and-components)).

With `window.keep-aspect` on, `PlayerWindowController` locks the window to the video's ratio through `contentAspectRatio`. With it off (the default), or without video, the window can have any size, and the picture is centered with black bars.

### Examples

A 1920x1080 video:

| Case | Drawable (`target.size`) | `destination` | Scaling |
| --- | --- | --- | --- |
| 1280x720 pt window, Retina 2x | 2560x1440 | (0, 0, 2560, 1440) | Up 1.33x |
| 3024x1964 full screen | 3024x1964 | (0, 131, 3024, 1701) | Up 1.575x, black bars of 131 px above and 132 px below |
| The same with `video.rotate = 90` | 3024x1964 | (959, 0, 1105, 1964) | `displaySize` becomes 1080x1920; up 1.02x, black bars of 959 px left and 960 px right |

Changing `video.rotate` publishes `video.display-size` again and recompiles. With `window.keep-aspect` on, the window animates to the rotated ratio (in full screen, only the locked ratio changes). With it off, the window stays and only the black bars change.

### Changes that do not affect scaling

- **Refresh rate alone** (another display): it is not in `DisplayGraphInput`, so the plan is equal and no pipeline is rebuilt. Only the `FrameRateRange` is computed again, and set on `Flow.Render` if it changed.
