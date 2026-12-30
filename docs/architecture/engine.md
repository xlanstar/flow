# Playback engine

> Threads and their classes, core protocols, decoding, zero-copy, clock and A/V sync, state machine and seeking, presenter, and thumbnails. See [`architecture.md`](../architecture.md) for the overview.

## Thread model

`FlowEngine` creates and owns the threads. Module methods are called only on the threads listed here.

| Thread (name) | QoS / priority | Work |
| --- | --- | --- |
| Demux (`Flow.Demux`) | userInitiated | `DemuxWorker` calls `Demuxer.readPacket` through `PacketSource`; `PacketRouter` writes each track's `PacketQueue` |
| Video decode (`Flow.VideoDecode`) | userInitiated | Calls `VideoDecoder.decode`; an asynchronous decoder such as VideoToolbox writes the `FrameSink` from its callback |
| Audio decode (`Flow.AudioDecode`) | userInteractive | Decodes and resamples to the output format, limits peaks (see [Audio graph](audio.md#audio-graph)), measures loudness (see [Loudness normalization](audio.md#loudness-normalization)), and writes the `PCMBuffer` through `PCMSink` |
| Audio render (Core Audio IO thread) | real time | `AudioOutput` pulls samples from the core's `AudioRenderSource`. The core reads the `PCMBuffer`, adjusts the speed through `PCMResampler` under `display-resample`, applies volume and loudness gain, and reports the time heard to `SyncController`. **No locks, no allocation** |
| Subtitle (`Flow.Subtitle`) | userInitiated | Exists only while a subtitle track plays: calls `SubtitleDecoder.decode`, renders ahead with `SubtitleRenderer.render`, and writes the overlay queue (see [Subtitle thread](subtitles.md#subtitle-thread)) |
| Render (`Flow.Render`) | userInteractive, run loop with `CAMetalDisplayLink` | Selects the frame and overlay, calls `DisplayPipeline.render`, and starts a stopped clock when no audio drives it |
| Audio control (`Flow.AudioControl`) | userInitiated, serial `DispatchQueue` | Control plane: `AudioOutput.start`, `stop`, and `updateFormat` (see "Audio device control" below) |
| Thumbnail (`Flow.Thumbnail`) | utility, serial `DispatchQueue` | Reads, decodes, and draws [thumbnails](#thumbnails). Not part of the data plane, so it may block |
| Frame Graph (Swift tasks) | userInitiated | Exists only with a Frame Graph: pulls the segments in PTS order and writes the `FrameQueue` through the landing filter. Not a hot path, so Swift Concurrency is fine. `makeSegment` and a segment's `reset` run on a GCD global queue (see [Frame Graph](rendering.md#frame-graph)) |

**Between threads.** Data-plane threads exchange items only through the core's lock-free [SPSC ring buffers](#spsc-ring-buffer).

**Data plane to control plane.** There is no event stream:

- Progress of each generation (first frame queued, all frames queued, displayed, played out) is stored in atomics in `PlaybackAtomics`. `PlaybackMonitor` polls it through `MediaPipeline.progress()`, only during a load, a seek, a waiting [frame step](#frame-stepping), or playback. It never writes the clock.
- Fatal errors, decoder resets, audio output format changes, subtitle decoder errors, and Frame Graph rebuilds are reported with `Task { @MainActor }`. The only place that creates it is the closure `PlayerSession.request(for:subtitleTrack:route:ticket:)` passes as `PipelineRequest.onEvent`. A failed component stops working and reports once. After a reset the decoder gets no more packets of that generation.
- Display target changes arrive through `PresenterBridge`, also with `Task { @MainActor }`.
- Statistics are atomic counters (`PlaybackStatistics`).

**Control plane.** It runs on the main actor, except for starting and stopping the audio device. Each component has one owner:

| Component | Responsibility |
| --- | --- |
| `PlayerSession` | Maps Commands and Properties to the state machine, handles errors, and composes the components below |
| `LoadCoordinator` | The phases of `load`: opening, building, binding, loaded. A newer `load` or a `stop` supersedes it in any phase, and cancels its media while opening or building (see [Interruption](#interruption)). Routes data-plane events to the load that built the pipeline and holds them until that load finishes. A `load` first waits for an attach in progress; before building, `DisplayOutput.prepare` chooses the presenter and runtime |
| `PipelineEventPolicy` | What a data-plane event does (see [Decoding](#decoding)): a demuxer error fails playback, a decoder error switches to the next decoder, a reset keeps it. An output format change renews the audio decoder, and a change of the passthrough conditions replaces the output (see [Passthrough](audio.md#passthrough)). Decoding then starts again from the position. A subtitle decoder error only turns subtitles off |
| `MediaPipelineBuilder` | Opens the media, chooses tracks, and creates queues and components in the background. Thumbnails share the opening and track choice |
| `MediaPipeline` | One media's generation, clock, and playback control: seek, play and pause, rate and volume, progress snapshot |
| `SyncController` | The only writer of one media's `PlaybackClock` (see [Clock and A/V sync](#clock-and-av-sync)) |
| `DemuxStage`, `VideoTrackPlayback`, `AudioTrackPlayback`, `SubtitlePlayback` | Each owns one data-plane thread and its worker. `MediaPipeline` starts and stops them as `PipelineStage`s (`start`, `requestStop`, `join`). Tracks also own their format, the components tried (`ComponentSelector`), and the switch to another; audio also owns its output. With a Frame Graph, `VideoTrackPlayback` also owns a `FrameGraphStage` (tasks instead of a thread); `VideoPathFactory` makes another path when `render.frame-nodes` needs one |
| `PipelineCommandQueue` | Runs decoder switches, audio format changes, output replacement, subtitle switches, and Frame Graph rebuilds of one media, one at a time and in order |
| `DisplayOutput`, `DisplayBinding` | The Render thread, the presenter and runtime pair (`DisplayRoute`), and each media's `RenderLoop` and Display Graph (see [Threads and components](rendering.md#threads-and-components)) |
| `PlaybackMonitor` | Polls progress. `RestartTracker` decides from progress and time when playback restarts (`playbackRestart`) and ends. The `load` and `seek` signposts last until the restart; observers handle the restart, the end, and the position |

**No blocking on the main actor or the cooperative pool.** Module calls that may block (opening a source or demuxer, a component's `make`, `support` queries) run on a GCD global queue through `offPool`. The cooperative pool has one thread per core, so on a Mac with few cores a handful of blocked calls would stop every task.

**Audio device control.** `AudioOutput.start`, `stop`, and `updateFormat` block on device IPC (`start` takes 150-310 ms on Bluetooth headphones), so `AudioOutputControl` calls them one at a time on `Flow.AudioControl`. It is not an actor, because blocking would hold a cooperative pool thread.

- The control plane sets only the desired state (playing, or kept stopped for a format change) and returns at once. The queue moves the device to the latest desired state, so presses of play and pause during a slow `start` cost at most one more transition. A failed `start` waits for the next request.
- `SyncController` updates `playing` and the clock synchronously. While paused, the renderer outputs silence and leaves the clock alone, so stopping the device late only delays releasing IO resources. On play, the first audio samples start the clock anyway.
- `setRate` and `flush` are called directly on the main actor. Like reading `format`, they do not wait for a start or stop.
- During a format change the output stays stopped until the renderer has the new format's ring. A pipeline is released only after the device stopped.

### Batched wakeups

Once a queue reaches its high water, the producer sleeps until the consumer takes it down to the low water, then refills it in one burst (`videoFrameLowWater`, `packetLowWater`, `audioLowWater`, `overlayLowWater` in `EngineConfiguration`). Threads and `VTDecoderXPCService` therefore wake once per batch, not once per frame or packet.

Queues decide who to wake. `PacketQueue`, `FrameQueue`, `OverlayQueue`, and the marks of `PCMBuffer` are `WakingRing`s (an `SPSCRing` with a `Wakeup` at either end); PCM samples follow the same rule through `RefillWakeup`:

- **Push** wakes the consumer when the ring goes from empty to non-empty. The Render and Audio render threads are driven by the display link and the audio callback, so their rings use `NoWakeup`, a type parameter that costs nothing.
- **Take** wakes the producer when what remains is at or below the low water. If the producer waits on a full ring (`PacketQueue`, the `PCMBuffer` marks), taking from a full ring wakes it too. The Demux thread waits when any track's ring is full and reads on as soon as there is room, so badly interleaved files do not starve the other track. For the other queues, full just ends a batch.

With a Frame Graph:

- The Video decode thread writes the root queue (`RootFrameQueue`), and the first segment wakes it at the low water.
- The Frame Graph's task writes the `FrameQueue` up to its read-ahead depth. The Render thread resumes that task through `TaskWakeup` once the queue is one batch below that depth (`videoFrameHighWater - videoFrameLowWater`), and does not wake the Video decode thread.
- Adding the first node or removing the last during playback switches which producer the `FrameQueue` wakes (see [Frame Graph](rendering.md#frame-graph)).

Other wakeups:

- `VideoFrameSink` wakes the Video decode thread when it drops a frame of an old generation, and `SeekLandingFilter` when it holds back a frame before the landing point. `framesInFlightDidDecrease` wakes it only while the `FrameQueue` is at or below the low water, so frames held for reordering cause no useless wakeups.
- The Render thread wakes the Subtitle thread by display time (`refillAt`). The Subtitle thread wakes a paused Render thread through `RunLoopWakeup` (see [Overlay queue](subtitles.md#overlay-queue)).

Producers decide only whether to refill. Video decode and Audio decode use `Refill` for the hysteresis, read and written only by the producer thread. The Demux thread fills to `packetReadahead`. The Subtitle thread renders to `overlayLookahead` or until its queue is full.

Video decode, Audio decode, and Subtitle share `PacketConsumerLoop`, generic over their stage. It handles stop and halt, waiting, generation sync, dropping stale packets, and reporting a failure once. Two rules keep the Demux thread from stalling on a full ring:

- Stale packets are dropped even while the stage takes none, as Audio decode does while paused.
- After a failure, packets the stage still admits (Audio decode, Subtitle) are taken and dropped.

`PlayerSession` checks the water levels at creation through `EngineConfiguration.violations`. The subtitle packet ring's low water is 0.

### Frame budget

`VideoFrameBudget` computes the `FrameQueue` capacity and the frames a decoder's surfaces must cover; the decoder adds only its internal needs. `display` covers the last queue to the display and sets the `FrameQueue` capacity. `decoderHeldFrames` covers everything from the first queue on and is the `heldFrames` given to the decoder. Without a Frame Graph both queues are the `FrameQueue`.

- **Decoder delay**: `VideoDecoder.outputDelay` is the most frames a decoder keeps after a call returns, besides `framesInFlight` (reordering, frame threads). Any later `decode` or `drain` may output them all at once. It is fixed after `make`. A decoder above `VideoDecoderLimits.maxOutputDelay` (24: 16 for H.264/HEVC reordering plus 8 for frame threads) counts as failed, and the next one is tried.
- **Queue**: before a call the queue is below the high water; a call outputs at most one frame plus every delayed frame, and `SeekLandingFilter` holds one more. The `FrameQueue` therefore holds at most `videoFrameHighWater + maxOutputDelay + 1` frames, rounded up to a power of two (32 with the defaults), and no burst overflows it. `framesOverflowed` is only a safeguard. The bound is the limit, not the current decoder's delay, because the queue is made at load and a decoder switched to later may delay more.
- **No split output**: a normal decode call can also output every delayed frame (an IDR ends the previous epoch, HEVC bumping), so splitting `drain` would not help, and per-frame backpressure would make every decoder buffer what it cannot push. Queue slots hold only a `VideoFrame`; surfaces belong to the decoder or the queue anyway, so a larger capacity costs no pixel memory.
- **Surfaces**: `heldFrames` is what the core holds at once: the queued frames above, the runtime's `maxFramesInFlight` (3 in `FlowMetal`), and the frame on screen. For thumbnails it is the 4 slots of `ThumbnailSink`. A decoder with a fixed pool adds its reference frames and frames being decoded. VideoToolbox manages its own pool, ignores `heldFrames`, and returns `false` from `usesHeldFrames`.
- **With a Frame Graph**:
    - The root queue holds `videoFrameHighWater + maxOutputDelay` frames, rounded up to a power of two.
    - The `FrameQueue` holds at most `maxPrereadFrames` (63) frames plus the one held back by the landing. At load it takes the larger capacity of either writer (64 with the defaults), so nodes added later need no new queue.
    - `maxHeldFrames` of each segment is computed from the last to the first. The last gets those 64 frames plus `maxFramesInFlight` and the frame on screen. Any other gets the next segment's limit plus its `heldInputFrames` plus one frame inside its `next()`, since a segment may pass input frames through as output. These are pool limits; the read-ahead depth decides what is really held.
    - `decoderHeldFrames` is the root queue plus the same sum for the first segment. When `render.frame-nodes` or the display runtime changes and it exceeds the current decoder's `heldFrames`, the decoder is replaced if its `usesHeldFrames` is `true`.

### Thread classes

The data plane runs only on `Thread`s and system threads (Core Audio IO, display link). It uses SPSC ring buffers, not Swift Concurrency or GCD ([ADR 6](../architecture.md#decisions)). When a rule conflicts with a measurement, the measurement wins and this section is updated.

| Class | Threads | Why |
| --- | --- | --- |
| Hard real-time | Audio render | A missed deadline is an audible glitch |
| Soft real-time | Render | Each vsync has a fixed budget; missing it drops a frame |
| Throughput | Demux, Video decode, Audio decode, Subtitle | Queue depth absorbs latency; FFmpeg and VideoToolbox allocate, lock, and block inside each call |

| Action | Hard real-time | Soft real-time | Throughput |
| --- | --- | --- | --- |
| `await`, `Task {}`, GCD | Forbidden | Forbidden | Forbidden, except reporting the events listed in [Thread model](#thread-model) |
| Locks in Flow code | Forbidden | Forbidden | Forbidden |
| Allocation in Flow code | Forbidden | Forbidden | Avoid; preallocate whatever can be |
| Libraries and system APIs that allocate or lock inside | Forbidden | Allowed (Metal, CoreVideo) | Allowed (FFmpeg, VideoToolbox, CoreMedia) |
| Blocking (I/O, IPC, waiting) | Forbidden | Forbidden, including waiting for the GPU and a `nextDrawable` that may wait | Allowed, but the control plane must be able to interrupt it (see [Interruption](#interruption)) |
| Logs and signposts | Forbidden, signposts included | `Logger`, `FlowSignpost.begin`/`end` | `Logger`, `FlowSignpost.begin`/`end` |
| Releasing the last reference to an object | Forbidden (runs `deinit`/`free`) | Forbidden for C library objects; allowed for CoreVideo objects | Allowed |

- The rules cover the processing phase (`readPacket`, `decode`, `render`, and so on). Objects Flow owns are allocated at creation (`Factory.make` or `init`).
- The Audio render thread holds no references. `AudioSourceProxy` reads the renderer through a reference that does not retain it; the control plane owns the renderer and swaps it only while the output is stopped (`OutputStopped`).
- The Render thread releases the `VideoFrame` and `OverlayFrame` it replaces, returning each `CVPixelBuffer` to its pool, and a `DisplayPipeline` when it is replaced or unbound (see the lifecycle contract in [Core protocols](#core-protocols)).
- `nextDrawable` is called on the Render thread only before the first frame is drawn, when no drawable of the display link is in flight, so it does not wait (see [Threads and components](rendering.md#threads-and-components)).
- A callback has the class of the thread it runs on and must never block. Blocking VideoToolbox's output callback stalls the decoder.
- Rules for specific threads: [Decoding](#decoding), [Render thread](rendering.md#threads-and-components), [Audio render](audio.md#render), [C libraries](packages.md#c-libraries).

**Common violations** (forbidden in both real-time classes, avoided in throughput):

| Code | Problem | Use instead |
| --- | --- | --- |
| `Mutex`, `NSLock`, `os_unfair_lock`, hopping to `@MainActor` | Priority inversion | `Atomic` and an SPSC ring buffer |
| Creating a class instance or a capturing escaping closure | Heap allocation | Create it in `Factory.make` or `init` and reuse it |
| Growing an `Array`, `Data`, or `String`; string interpolation; writing to a shared `Array` | Allocation or copy-on-write | A preallocated `UnsafeMutableBufferPointer` |
| Storing a value larger than 3 words in `any P` | Existential box allocation | A concrete or generic type |
| Throwing for normal states such as EAGAIN or EOF | Allocates an error | A return value; throw only for errors |
| `print`, `String(format:)` | Allocation and I/O | `Logger`, `FlowSignpost` |

**Verify with Instruments:**

- Allocations, filtered by thread, in steady playback: none on the Audio render thread, none from Flow code on the Render thread, and a stable count per packet against the baseline on throughput threads (measured automatically, see [Memory](../benchmark.md#memory)).
- System Trace: no locks or blocking in the Audio render callback; no blocking or priority inversion on the Render thread; throughput threads block only in I/O or libraries, and interruptibly.

#### Interruption

A read may be stuck in I/O, such as a dropped network, and stopping or replacing the media must not wait for it. `MediaSource.cancel()` and `Demuxer.cancel()` may be called on any thread. They make a `connect`, `read`, `readPacket`, or `seek` in progress return soon and every later call throw, and cannot be undone. The default does nothing, for implementations that never block for long. When both are cancelled, the demuxer goes first, so a read the source cuts short is not taken for the end of the stream.

- **Opening a source** has two phases. `MediaSourceFactory.open` does no I/O that can stall. The core (`SchemeMediaOpener`) registers the source with the load's `MediaCancellation`, then calls `MediaSource.connect()`, where stalling I/O starts and cancellation takes effect. If `connect` fails, the next factory is tried. `isSeekable` and `length` are valid only after `connect`. Sources that need no connection (`FileSource`) keep the empty default.
- **Sources a demuxer opens** itself (HLS playlists and segments) go through `MediaOpener`, which `SchemeMediaOpener` connects. `MediaOpener.cancel()` interrupts sources being connected and cancels those still in use (held weakly). Later opens throw `CancellationError`, on which the demuxer stops as if cancelled. While the demuxer is being made, the `MediaCancellation` of the load or thumbnail calls it; afterwards the demuxer's own `cancel()` does.
- **Demux**: `DemuxStage.requestStop` cancels the `PacketSource` (the demuxer and its source). Errors thrown by reads after that are not reported.
- **Load**: each `load` has a `MediaCancellation` that records the source being opened, the `MediaOpener`, and the demuxer; anything added after cancellation is cancelled at once. It is cancelled when a newer `load` or a `stop` supersedes the load while opening or building. Once the pipeline is built, `requestStop` cancels the media instead.
- **Thumbnails**: `ThumbnailWorker.cancel()` cancels its source, `MediaOpener`, and demuxer before the worker is released. Only when the registered components change does a job in progress finish instead.
- **Implementations**: `FFmpegDemuxer` sets an `AVIOInterruptCB`, and `MediaSourceIO` checks before each read; after cancellation, an end of stream reported by libavformat becomes an error. A `pread` in progress in `FileSource` cannot be interrupted; the next read throws.

### SPSC ring buffer

`SPSCRing` (`FlowModuleAPI`):

- The capacity is a power of two fixed in `init`, which allocates the storage.
- Each ring has exactly one producer thread and one consumer thread.
- The producer writes the element, then stores the tail with `.releasing`; the consumer loads the tail with `.acquiring`. The head works the other way around.
- After a seek the consumer drops stale items by `generation`; nothing is cleared under a lock (see [State machine and seeking](#state-machine-and-seeking)). `Generation` compares correctly across `UInt32` wraparound. Facts about a generation (first frame queued, displayed, and so on) are `GenerationFlag`s that store the generation they hold for, so a seek resets nothing.
- Where only the latest value matters, `LatestMailbox` (`FlowModuleAPI`) replaces the ring: seeks and subtitle routes for the Demux thread, the layout for the Subtitle thread, the targets of `OffscreenPresenter`. It is a triple buffer in which a new value replaces one not taken yet. Neither end waits or allocates, and continuous scrubbing never loses the latest seek to a full queue.

## Core protocols

Defined in `FlowModuleAPI`. Implementations register factories; `FlowEngine` chooses and creates them. The main ones:

```swift
public protocol MediaSource: Sendable {
    var url: URL { get }
    var isSeekable: Bool { get }   // valid after connect
    var length: Int64? { get }     // valid after connect
    /// Control plane, once before reading; I/O that can stall starts here
    func connect() throws
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int
    /// Any thread
    func cancel()
}

public protocol Demuxer: AnyObject {
    var tracks: [Track] { get }
    /// Embedded files (subtitle fonts); fixed after make, empty by default
    var attachments: [Attachment] { get }
    /// Fixed after make, true by default; false for live streams and unseekable sources
    var isSeekable: Bool { get }
    /// Before the first readPacket, and again on the Demux thread when the subtitle track changes;
    /// a track enabled later delivers packets from the next seek on
    func setEnabledTracks(_ indices: Set<Int>)
    func readPacket() throws -> Packet?            // nil = end of stream
    func seek(to time: MediaTime, mode: SeekMode) throws
    /// Any thread
    func cancel()
}

/// accepting: the layouts the decoder's downstream can sample
public protocol VideoDecoderFactory: Sendable {
    var id: String { get }
    /// .hardware / .software / .none(reason:); .none if no layout it can output is in accepting
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport
    /// Frames go to `sink`; the core owns the queue behind it
    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
    /// For thumbnails, at lower priority where possible; make by default
    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
}

public protocol VideoDecoder: AnyObject {
    /// Layout of every frame; fixed after make, so the Display Graph compiles before the first frame
    var outputFormat: VideoPixelFormat { get }
    /// false if the decoder converts its native layout to outputFormat; fixed after make
    var outputIsNative: Bool { get }
    /// Packets an asynchronous decoder took and has not answered yet, counted toward the high water; 0 if synchronous
    var framesInFlight: Int { get }
    /// Most frames kept after a call returns (reordering, frame threads); fixed after make
    var outputDelay: Int { get }
    /// Whether the pool is bounded by make's heldFrames; true by default
    var usesHeldFrames: Bool { get }
    func decode(_ packet: Packet) throws
    /// End of stream: outputs every frame still inside, such as reordered B-frames
    func drain() throws
    func flush()
}

/// Implemented by the core; never blocks. Backpressure is `FlowEngine` pausing `decode` calls.
/// Holds no decoder, so a decoder may hold its sink strongly
public protocol FrameSink: AnyObject, Sendable {
    /// Video decode thread or decoder callback, one at a time, in increasing PTS order
    func push(_ frame: VideoFrame)
    /// From the callback, when framesInFlight went down without a push (dropped, failed, or held frame),
    /// so the core can resume decoding; extra calls are harmless
    func framesInFlightDidDecrease()
}
```

`MediaSource`, `AudioDecoder`, `SubtitleDecoder`, `SubtitleRenderer` (see [Subtitles](subtitles.md)), `AudioOutput`, and `Presenter` follow the same factory and instance pattern. `AudioDecoder` writes the core's `PCMSink` under the same rules as `FrameSink`. The core chooses `Presenter` and `DisplayRuntime` as a pair (see [Runtime interface](rendering.md#runtime-interface)).

**Stream description:**

- **Codec**: `CodecID` is an open string type that depends on no library. Its names are FFmpeg's codec descriptor names (`ffprobe -codecs`), with constants for common codecs ([ADR 26](../architecture.md#decisions)). Demuxers pass on names without a constant unchanged; `.unknown` means unidentified, and no decoder supports it. `codecTag` is the container's fourcc, or `nil`.
- **Chroma format**: `VideoFormat.chromaFormat` (`ChromaFormat`) describes the source as it is, including monochrome, 4:1:1, and 4:4:0. It is `nil` when unknown or not Y'CbCr. RGB that H.264/HEVC code as 4:4:4 with the identity matrix is also `nil`, and `VideoFormat.isRGB` detects it. `chromaBitDepth` may differ from luma and is `nil` for monochrome. These fields decide the frame layout, so they have no default; values the specification implies (H.264 below High profile is 8-bit 4:2:0) are facts, not defaults. Frame layouts use a separate type, `ChromaSubsampling` (4:2:0, 4:2:2, 4:4:4), so a source that cannot be laid out cannot pass for one that can ([ADR 20](../architecture.md#decisions)).
- **Reorder depth**: `VideoFormat.reorderDepth` is the most frames that precede a picture in decode order and follow it in display order. The demuxer reads it from the SPS: H.264 `max_num_reorder_frames` (inferred from profile, POC type, and level when absent), HEVC `sps_max_num_reorder_pics` of the highest sub-layer, and the largest of several SPS. It is `nil` when unknown.
- **Channel layout**: `AudioFormat.channelLayout` is `.positions` with channels in bit order (FFmpeg's `AVChannel` bits; the first 18 are WAVEFORMATEXTENSIBLE's `dwChannelMask`), or `.unknown(count:)` when positions are unknown or in another order (ambisonics). `blockAlign` is the bytes per coded block, or `nil`. `PCMFormat` describes the decoded output.
- **Configuration record**: `VideoFormat.extradata` holds the ISO BMFF record (avcC, hvcC, av1C; for VP9 the `vpcC` payload with version and flags), which is also Matroska's CodecPrivate. The demuxer builds one when the container has none (VP9; H.264/HEVC in MPEG-TS and AVI, see [FFmpeg](modules.md#ffmpeg)). ProRes has none.
- **Packet**: `owner` keeps `bytes` alive. A decoder may hold it past `decode` and release it on any thread, as VideoToolbox does. `padding` is the number of zero bytes readable after `bytes`. Container trimming arrives in contract fields that decoders must apply: `isDiscardable` means decode for reference only, `trim` is the audio samples to drop at either end (such as AAC priming). Decoder output depends only on contract fields, never on the type of `owner` (see [C libraries](packages.md#c-libraries)).
- **Geometry**: `FrameGeometry` (rotation in 90-degree steps, mirroring, pixel aspect ratio) comes from the container (MP4 display matrix, Matroska DisplayWidth/DisplayHeight and projection) or the bitstream (SAR). It is stored in `VideoFormat.geometry`, and decoders copy it to each frame. Pixels keep the stored orientation; the Display Graph's `scale` step applies `VideoFormat.geometry` (see [Built-in steps](rendering.md#built-in-steps)).

**Field order:**

- `VideoFormat.fieldOrder` (progressive, top first, bottom first) comes from the container (MOV `fiel`, Matroska FieldOrder). FFmpeg's TB and BT orders count as undeclared, because muxers disagree on their meaning.
- Without a container value, a stream is progressive when the bitstream says so: H.264 `frame_mbs_only_flag` in every SPS, HEVC `general_progressive_source_flag` without `general_interlaced_source_flag`, MPEG-2 `progressive_sequence`, and always VP8, VP9, and AV1. Otherwise it is `nil`.
- `VideoFrame.fields` is per frame. `order` is always progressive in a stream declared progressive. `repeatedFields` counts fields shown beyond the frame's two (FFmpeg's `repeat_pict`); the frame's duration already includes them.
- `FlowFFmpeg` takes them from libavcodec. `FlowVideoToolbox` takes them from the H.264 parser (`pic_struct`, field POCs) and ProRes frame headers. HEVC fields are pictures of their own, so HEVC frames are progressive, as are those of `FlowDav1d` and external modules. Metal Frame Graph segments keep the input frame's fields unless they change the frame rate; VapourSynth output is progressive.

**Soft telecine** repeats a field in every other frame, so the container's 3:2 timing is kept:

- `VideoFormat.frameRate` is the average of the decoded frames (24000/1001 for film), and `VideoFormat.timeGrid` is the grid their times fall on (the field rate, 60000/1001). Other streams have no `timeGrid`.
- `StreamSpec.pacingRate` (`timeGrid`, else `frameRate`) sets the refresh rate (see [Clock and A/V sync](#clock-and-av-sync)), so 60 Hz and 120 Hz displays show each frame for its number of fields. A Frame Graph segment keeps `timeGrid` if it keeps the frame rate, and loses it if it changes the rate. A Metal segment that raises the rate then interpolates in the film's even time, which `repeatedFields` gives, not on the 3:2 grid (see [Metal](modules.md#metal)).
- `FlowFFmpeg` detects it from the durations of the first 8 frames: each is 3 or 2 fields, with counts that differ by at most one. Candidates are H.264 with `pic_struct_present_flag` (field rate `time_scale / num_units_in_tick` from the VUI) and MPEG-2 without `progressive_sequence` (twice the sequence header's rate). Durations come from the index in MP4 and MOV; MPEG-TS reads those frames ahead when opening. Matroska indexes only keyframes, so it is never detected there.

**Lifecycle contract:**

| Phase | Methods | Thread | Rules |
| --- | --- | --- | --- |
| Create | `Factory.make` | Control plane, on a GCD global queue (`offPool`). `MediaPipelineBuilder.build` makes the video decoder and the audio components in parallel. `PresenterFactory.make` and `DisplayRuntime.connect` run on the main actor | Synchronous; may block, allocate, and throw. On failure `FlowEngine` tries the next implementation |
| Prepare | `DisplayRuntime.preparePipeline` | Background task (`@concurrent`, neither the main actor nor the Render thread), one at a time per binding. `isPipelinePrepared` runs on the main actor | May allocate and wait for compilation. Must not touch the connection or presenter. Leaves failures for `makePipeline` to throw. Not applied after `unbind` cancels it (see [Compilation](rendering.md#compilation)) |
| Process | `readPacket`, `decode`, `render`, ... | Data plane (see [Thread model](#thread-model)) | No `await`. Locks, allocation, and blocking follow the [thread classes](#thread-classes) |
| Start and stop | `AudioOutput.start`, `stop`, `updateFormat` | `Flow.AudioControl` | May block on the device; one at a time. `setRate`, `flush`, and `format` must not wait for them |
| Flush | `flush`, `seek`, `FrameSource.reset` | The component's own data-plane thread. `AudioOutput.flush` runs on the control plane and returns at once. `reset` runs on a GCD global queue for the Frame Graph's supervisor task: root first, and never while a segment's `next()` runs | Drops internal state only; releases no resources |
| Release | `deinit` | Control plane, after the last processing call. A `DisplayPipeline` is released on the Render thread when replaced or unbound | A `DisplayPipeline`'s `deinit` must not wait for the GPU. A `DisplayConnection` is released on the control plane after all its pipelines and may wait for the GPU. When it is kept across loads, `releaseIdleResources` is called on the control plane each time all its pipelines are gone, and may wait too |

**Output contract** of every video decoder:

- Output IOSurface-backed `CVPixelBuffer`s, read-only from then on, with complete `ColorInfo`, and **convert no colors**. The Display Graph does YUV to RGB, so quality is the same for every decoder.
- `ColorInfo` is authoritative. Color attachments on the `CVPixelBuffer` are not part of the contract and may be incomplete: VideoToolbox gets only a BT.709 transfer function, because with others it builds a `CGColorSpace` per frame. An output that needs attachments sets them from `ColorInfo`.
- Output in display order with increasing PTS. Reordering and PTS repair belong to the decoder module (see [Decoding](#decoding)).
- Fill in a missing `duration`. VideoToolbox reuses the previous frame's, which keeps the stream's timescale and follows VFR, and starts from `VideoFormat.frameRate`. `FlowFFmpeg` and `FlowDav1d` share `PacketTimeline` (`FlowModuleAPI`), which records each packet's PTS, duration, generation, and `isDiscardable` by sequence number and applies these rules on output.

## Decoding

**Choice.** `FlowEngine` asks every registered factory for its `support()` of the `VideoFormat`. `.hardware` comes before `.software`. Within a tier, the owner's place in `ComponentStore.owners` decides (modules follow the App's composition order; an external module may declare another place), then registration order within an owner. `.none` carries a reason in English, such as `12-bit is not supported`. All components, including demuxers, audio outputs, presenters, runtimes, and subtitle components, are made through `ComponentSelector`, which tries candidates in order and records the ID and reason of each failure, at load and on every later switch.

**Fallback.** When creating or decoding fails fatally, the next factory is used:

- Playback decodes again from the current position in a new generation with `.exact` (from the previous keyframe to the target). This is not a user seek: no `seek` Event, no state change. A load or seek still in progress is issued again with the same target and landing in a new generation (see [Frame stepping](#frame-stepping)).
- If the new decoder's output format differs, `DisplayBinding.setSource` recompiles the Display Graph for the new `StreamSpec`. Frames of the old format left in the queue are not drawn.
- The new decoder is made in the background from the factories registered at that time, skipping those that failed. Reselection after a module is enabled or disabled uses the same switch, but the old decoder does not count as failed (see [Enabling and disabling](modules.md#enabling-and-disabling)).
- Decoder switches, audio format changes, and subtitle switches each stop a thread, swap a component, and start the thread again, so `PipelineCommandQueue` runs them one at a time.
- When every decoder failed, playback goes to `error` with each failure (also those at load) and each `.none` reason in `PlayerError.detail` and the log.
- At load, a track without a decoder does not play and the reasons are logged. If neither video nor audio plays, `noPlayableTrack` lists them.
- Audio follows the same rules, with one exception: if there is video, losing every audio decoder or output disables only audio, and video runs on host time (as in the [playback rules](../codecs.md#playback-rules)). The Audio decode thread keeps taking packets, and each generation's audio ends at once, so the Demux thread never waits on a full ring.
- Decoders throw only for errors they cannot continue from and skip corrupt packets themselves, so a decoder that threw is not retried.

**Reset.** A video decoder that can continue but lost its reference frames (VideoToolbox after sleep or a GPU change) throws `VideoDecoderError.resetRequired`. The core keeps the decoder, sends it no more packets of that generation, and decodes again from the position; the new generation starts with `flush`. A second reset before the first frame of the generation that the reset started counts as a fatal error.

**Format negotiation** ([ADR 21](../architecture.md#decisions), like FFmpeg's `get_format`). The core passes the layouts the decoder's downstream accepts as `accepting` to `support` and `make`, at load and on every switch: the first segment's with a Frame Graph, otherwise `DisplayRuntime.acceptedPixelFormats` (see [Runtime interface](rendering.md#runtime-interface)), and `ImageRuntime`'s for [thumbnails](#thumbnails). The decoder picks its native layout from the set. If none of its layouts is in it, `support` returns `.none` (such as `no accepted layout for 10-bit 4:2:2`), before any session is made. After `make` the core still checks `outputFormat` and treats a violation as a failed decoder. `outputIsNative` is listed in the `video` [statistics](player-api.md#statistics).

**Decoder calls:**

- `kVTDecodeFrame_EnableAsynchronousDecompression` does not keep `VTDecompressionSessionDecodeFrame` from blocking, so it is called only on the Video decode thread.
- VideoToolbox runs the output callbacks of one session in order, one at a time (measured), so state touched only by the callback, such as the reorder buffer, needs no lock.
- libavcodec may wait for its frame threads and dav1d for its workers (`flush` waits for them to stop), so both are called only on the decode thread.

**VideoToolbox output layouts** (`FlowVideoToolbox`). Each source has exactly one layout, chosen by chroma format and bit depth, with range following the source; any other would cost VideoToolbox a conversion. RGB in HEVC decodes as 4:4:4 with G, B, R in the Y', Cb, Cr planes.

| Source | 8-bit | 10-bit |
| --- | --- | --- |
| 4:2:0 | `nv12` | `p010` |
| 4:2:2 | `nv16` | `p210` |
| 4:4:4, RGB | `nv24` | `p410` |
| Monochrome | `gray` | `gray10` |
| ProRes 422 / 4444 | - | `p216` / `p416` (10- or 12-bit in 16 bits) |

What counts as native was measured with sessions created without `kCVPixelBufferPixelFormatTypeKey` (M4 Max, instructions per 1080p frame):

- With `kCVPixelBufferMetalCompatibilityKey`, native output is always a lossless compressed layout (`&8v0`, `&xv2`, `&L08`), which the public Metal API samples only as compressed bytes. Without the key it is the uncompressed layout of the same structure. Requesting that one adds only decompression (about 10-16% in `VTDecoderXPCService`) and counts as native: 8-bit `420v`, `422v`, `444v`, monochrome `L008`/`L010`, and ProRes `sv22`/`sv44`. Asking for 4:2:0 from monochrome would add about 85%.
- **10-bit except monochrome is converted.** The uncompressed native layouts are the packed `p420`, `p422`, `p444`. Each texel holds three samples, so bilinear filtering along a row would have to run in the kernel, which costs more GPU time than decoding saves. Flow requests `x420`, `x422`, `x444`: about 18-25% more than lossless compressed and 3-5% more than packed. For `play-2160p60-hevc-hdr10`, packed would save about 9% of the instructions per frame and 66 MB of footprint in `VTDecoderXPCService`.
- **Bit depth always follows the source**, because converting it costs about 70-80% more.
- **ProRes 4444** with alpha is natively the packed `y416`. The Display Graph has no alpha, so Flow always requests `sv44` and drops it. The format does not tell whether there is alpha, so 4444 is always reported as converted.
- **ProRes** has no configuration record; the codec type is the container's fourcc (`apco` to `ap4x`). On chips without a ProRes engine the session does not require hardware, and `support` returns `.software`.

**VideoToolbox display order.** HEVC output follows decode order even with temporal processing on (measured), and container PTS may be missing or wrong (PTS equal to DTS despite B-frames). `FrameReorder` therefore does not sort by PTS:

- The decode thread gets each packet's POC from FFmpeg's H.264/HEVC parser. Each IDR (H.264) or IRAP (HEVC) starts an epoch, and frames sort by `(epoch, POC)`. Only the parameter sets, H.264 SEI up to 1 KB (picture timing, for the [field order](#core-protocols)), and the first 1 KB of the first slice are copied into a preallocated buffer for the parser.
- Frames of earlier epochs are complete and go out at once. In the latest epoch the first frame goes out when more frames wait than the reorder depth (DPB bumping): `VideoFormat.reorderDepth`, at most 16, and 16 when unknown.
- PTS is then repaired like mpv's `crazy_video_pts_stuff`. Each frame takes the next DTS in decode order. DTS replaces a missing PTS, and every PTS once PTS was out of order more often than DTS. A frame later in display order with an earlier PTS counts as out of order, so the switch happens before a too-large PTS goes out. If the time is still missing or does not increase, it is the previous frame's PTS plus its duration. `flush` resets all of this.
- ProRes, VP9, and AV1 output one frame per packet in decode order, so each frame is its own epoch and the reorder depth is 0.

**VideoToolbox VP9:**

- VP9 is a supplemental decoder: `VTIsHardwareDecodeSupported` reports it only after `VTRegisterSupplementalVideoDecoderIfAvailable`. The factory registers it on first use, during the module's background warm-up (about 10 ms on an M4 Max).
- Only profiles 0 and 2 (4:2:0, 8- or 10-bit) are taken, and only with a hardware decoder. Profiles 1 and 3 go to `FlowFFmpeg`.
- A superframe (a hidden alt-ref frame with a shown one) is sent whole.

**VideoToolbox AV1:**

- Reported only on chips with an AV1 decoder (M3 and later), without registration. Other chips use dav1d.
- Only Main profile (4:2:0 or monochrome, 8- or 10-bit) is taken. Sessions for High (4:4:4) and Professional (4:2:2, 12-bit) cannot be created (M4 Max), so they go to dav1d.
- `VTDecoderXPCService` takes about 3.7 M instructions per 1080p 10-bit frame for the lossless compressed `&xv0`, 8.1 M for `p420`, and 8.7 M for the requested `x420` (M4 Max).
- VideoToolbox applies film grain, bit-identical to dav1d. At 1080p24, Flow plus `VTDecoderXPCService` takes about 2.7 M instructions per frame, against about 47 M with dav1d (`play-1080p24-av1` and `play-1080p24-av1-sw`).

**Software decoding** (`FFmpegVideoDecoder` in `FlowFFmpeg`, `.software`, the fallback for VideoToolbox):

- **Buffers**: `get_buffer2` takes an IOSurface buffer from a `CVPixelBufferPool` and locks its base address, and libavcodec decodes straight into its planes. When libavcodec frees the `AVBufferRef`, the buffer is unlocked and released to the pool (listed in `scripts/zero-copy-allowlist`).
- **Size**: buffers have the track's picture size. Extended pixels on the right and bottom give the room `avcodec_align_dimensions2` and overreads need; rows and planes are 64-byte aligned. A picture size or pixel format other than the track's is a fatal error, so the next decoder is tried.
- **Limit**: `kCVPixelBufferPoolAllocationThresholdKey` allows reference frames plus frame threads plus `heldFrames` (see [Frame budget](#frame-budget)). Needing more is an error, not a new allocation.
- **Layouts**: libavcodec writes planar Y'CbCr with samples in the low bits: `yuv420p`, `yuv422p10`, `yuv420p12`, and so on. 4:0:0 is `gray`, `gray10le`, or `gray12le`; H.264 instead fills neutral chroma, so it is three planes. RGB (H.264 High 4:4:4 Predictive, HEVC RExt, VP9 profiles 1 and 3) is `gbrp`, `gbrp10`, or `gbrp12`. Layouts outside `accepting` or without an equivalent (14-bit) return `.none`; nothing is converted. H.264 above 10-bit also returns `.none`, because no available encoder makes a sample to verify it.
- **Threads**: `decode` and `drain` output everything before returning, so `framesInFlight` is 0. Playback uses at most 6 frame threads, with slice threads on. Each after the first adds a frame of delay and a buffer. Six decode 4K 10-bit HEVC at about 200 fps on an M4 Max, well above 4K60. Thumbnails use one.
- **`outputDelay`**: frame threads minus 1, plus the codec's reordering limit: 16 for H.264 (`MAX_DELAYED_PIC_COUNT`, as libavcodec grows its buffer when a stream lies) and HEVC (the DPB), 1 for MPEG-1/2/4, 0 for VP8 and VP9.
- **Time**: the packet's sequence number travels in `AVPacket.opaque` (`AV_CODEC_FLAG_COPY_OPAQUE`) to the frame, which takes its PTS, duration, and generation from that packet. Without a PTS it uses `best_effort_timestamp`, and if the time still does not increase, the previous PTS plus its duration.

**Software AV1** (`Dav1dVideoDecoder` in `FlowDav1d`, `.software`, the fallback for VideoToolbox; libavcodec does not decode AV1):

- **Buffers**: as above, through `Dav1dPicAllocator` (`PicturePool`, in `scripts/zero-copy-allowlist`). Extended pixels pad width and height to multiples of 128 plus 2 rows, and planes and rows are 64-byte aligned, as dav1d's `picture.h` requires. Creating the pool checks one buffer's plane positions and that Cb and Cr have the same stride. A picture size (superres, frame size override), layout, or bit depth other than the track's is fatal. The pool limit is 8 reference frames, the frame delay, 2 for the output and its film grain copy, and `heldFrames`.
- **Packets**: `dav1d_data_wrap` wraps the bytes without copying and holds `owner` until dav1d lets go, possibly on its own thread. This allocates one `Dav1dRef` per packet. The sequence number travels in `Dav1dDataProps`.
- **Layouts**: as for software decoding: planar, `gray` / `gray10le` / `gray12le`, and `gbrp` / `gbrp10` / `gbrp12` for RGB.
- **Calls**: one `dav1d_get_picture` after each `dav1d_send_data` until the packet is sent, because a second in a row waits for the oldest frame context. `drain` takes pictures until none is left. Corrupt OBUs cost that packet; running out of memory is fatal.
- **Threads**: playback uses at most 8, for which dav1d picks 3 frame contexts. On an M4 Max that decodes 4K60 10-bit at about 280 fps, against 300 fps with 16 threads in the same CPU time. `outputDelay` is `dav1d_get_frame_delay` (3). dav1d creates its workers at default QoS (measured; they do not inherit the creator's), below the Video decode thread. Thumbnails use one thread and no film grain.
- **Film grain**: dav1d applies it on the CPU into another buffer, leaving reference frames untouched, for about 36% more instructions per frame (`play-1080p24-av1-sw-grain` and `play-1080p24-av1-sw`).

## Zero-copy

From decoder output to display, pixels stay in IOSurface-backed `CVPixelBuffer`s and `MTLTexture`s. Counters, lint, and registered exceptions are in [`benchmark.md`](../benchmark.md#zero-copy).

- Every `CVPixelBufferPool` and VideoToolbox output sets `kCVPixelBufferIOSurfacePropertiesKey: [:]` and `kCVPixelBufferMetalCompatibilityKey: true`. Software decoders and Frame Graph segments create pools through `PixelBufferPool` (`FlowModuleAPI`), whose allocation threshold limits the buffers alive at once.
- Decoders output their native layout. The VideoToolbox exceptions are listed only in [Decoding](#decoding).
- Packets for VideoToolbox are wrapped with `CMBlockBufferCreateWithMemoryBlock` and a `CMBlockBufferCustomBlockSource` that releases them in `FreeBlock`. For libavcodec, `FlowFFmpeg`'s own packets lend their `AVBufferRef` (no allocation), and others are wrapped with `av_buffer_create`, which holds `owner`. A packet with less than 64 bytes of `padding` is copied, by libavcodec or, for text subtitles and passthrough, by `FlowFFmpeg`.
- An `MTLTexture` is created directly on the `CVPixelBuffer`'s IOSurface (see [`Metal4DisplayPipeline.render`](rendering.md#metal4displaypipelinerender)).
- `CVPixelBufferLockBaseAddress` is only for writing pixels the CPU produces: [subtitle overlays](subtitles.md#rendering), once per change, and [software decoding](#decoding) into the IOSurface. Pixels the GPU processes are never read on the CPU, except by [VapourSynth](modules.md#vapoursynth) segments: VapourSynth cannot use outside memory, so each end of a segment copies once.
- Otherwise never copy pixels with `memcpy`, `Data(bytes:)`, or `Array(buffer)`, and never convert formats or colors on the CPU (`sws_scale`, vImage).

## Clock and A/V sync

The clock and sync policy belong to `FlowEngine`; `AudioOutput` and `Presenter` only report timestamps.

**Clock**

- `PlaybackClock` is an anchor `(hostTime, mediaTime, rate)`, published as an atomic snapshot that any thread reads without a lock.
- **Writer**: only `SyncController` writes it.
    - Control-plane writes (holding at the target of a load or seek, pausing, changing the rate) wait for a real-time write in progress and always take effect.
    - A data-plane writer reads the clock's version first, then the state it decides from (generation, whether playing). If the version changed by the time it writes, it gives up and tries again at the next callback or vsync, so a stale write never undoes a pause or a seek.
    - A rate change during playback always writes, even the same anchor if the clock is stopped, so a start that read the old rate fails and retries with the new one. A rate change while paused does not write the stopped clock, because that could make the first frame's hold fail.
- **`ClockDriver`** decides what runs the clock in a generation:
    - `audio`: there is an audio track and its audio has not ended. The Audio render thread starts the clock and adjusts it toward the time heard.
    - `host`: otherwise, on host time. `play` starts the clock on the control plane if video is ready; if not, the Render thread starts it at the vsync, or the fallback timer while vsync is stalled, that finds it stopped. When audio ends, the Audio render thread first puts an adjusted clock back at `playback.rate`.
    - `display`: `display-resample` is locked for the generation and the clock runs. The Render thread runs the clock and audio follows. A stopped clock is still started by `audio` or `host`.
- **Start point**: the first start of a generation is at its resume point after a forward [frame step](#frame-stepping), else the target of an exact seek, else the first frame. Later starts continue where the clock stopped.
- While paused, before a generation ever started, the clock is held at the start point before the first frame is queued (`FrameQueueWriter`). Whoever then sees the frame, the Render thread or the monitor (playback may restart without a draw, see [State machine and seeking](#state-machine-and-seeking)), finds the clock there, so the position after a keyframe seek matches the picture.
- **Audio time** is the (sample time, host time) from `AudioOutput` minus the output latency (device, stream, safety offset, buffer, time-stretch). The latency is queried again when the device changes.
- When audio starts, the clock is anchored in the future, when the first sample is heard, so until then it reads up to one output latency early (about 200 ms on Bluetooth). The reported position (`SyncController.position`) is never before the generation's start. The clock itself is not clamped, because adjustment re-anchors from it; pausing in that window leaves it slightly early.
- An error below 50 ms (`hardResyncThreshold`) between audio and clock is closed by changing the rate by at most 0.5%. A larger error re-anchors at once, forward or backward. A running clock never steps back by less than 50 ms, which would repeat frames.
- Audio discontinuities (device change) and underruns re-anchor the clock.
- After `AudioOutput` stops and restarts, the host time it reports must match the samples it consumed. The core also never takes the time heard as earlier than now, so a stuck host time cannot move the clock back.
- The core gets time and waits through `HostClock`. Deadlines (monitor polling, the Render thread's fallback timer) are `HostTime`s, converted only to set a `CFRunLoopTimer`. Tests inject a virtual clock (`ManualHostClock`), which moves only when the test advances it.

**Sync modes** (Property `video.sync`)

- **`display-resample` (default)**: the display leads. Each frame shows for a whole or half-whole number of refreshes: 24p on 120 Hz for 5, 119.88 fps on 120 Hz for 1, 23.976p on 60 Hz alternating 3:2. Video speed changes by at most 1%. Audio is resampled by the same ratio, which also corrects the output device's drift (see [Resampling](audio.md#resampling)). It needs a top refresh rate within 1% of a whole or half-whole multiple of the played frame rate (`FramePacing` finds the `DisplayCadence`), and audio that is not passed through.
- **`audio`**: the audio clock leads (host time without audio). Video drops or repeats frames to follow, and audio is not changed. `display-resample` behaves this way when its conditions fail.

How `display-resample` locks:

- **Refresh grid**: `DisplaySync` (Render thread) counts slots of the top refresh rate from vsync presentation times. The period starts at 1/R and is refined by weighted least squares, so the callback rate (24 or 120 Hz) and skipped callbacks do not affect the clock. While locked, slot j shows media time `media0 + (j - j0) * V`, where V is the media time per refresh.
- **The clock never jumps.** It runs at the measured refresh rate, slewed by at most 1e-4 (5e-4 while more than 2 ms off, until within 1 ms, changing by at most 1e-4 per 100 ms), which brings the A/V offset to about 0. A lock at 24 Hz callbacks starts at most about 20.8 ms off and closes that in about 40 s. If the grid moves against the clock by more than a quarter slot, such as when the display link restarts at another phase, the grid is rebuilt from the clock, never the reverse.
- **Entering**: the grid has converged and is regular, measured speed is within 1%, and audio is not passed through, all for 1 second; if audio drives the clock, its error must also be below 2 ms.
- **Leaving**: speed off by more than 1.2%, an irregular grid, passthrough, or a new cadence (another display, the Frame Graph's output rate, `playback.rate`, `video.sync`). A pause, seek, or rate change writes the clock, and the lock yields at the next vsync; if the conditions still hold, it locks again without waiting. Vsync stops while paused, and the grid is kept on resume.
- **Audio follows**: while locked, the Audio render thread does not write the clock. It resamples at the clock's speed divided by `playback.rate`, and corrects the error between audio heard and clock by at most 0.1%, with a time constant of 4 s.
- **Faults**: a discontinuity, an underrun, or an error above 20 ms is a fault. Audio records it, then writes the clock as usual, and the Render thread leaves. It locks again only after 10 s, doubling with each fault up to 160 s, and starting over after 60 s locked. Drift correction at its limit for 10 s also leaves with the same wait, but is not counted as a fault.
- **Writes**: each Render thread write is based on its own last version. If anything else wrote in between, it leaves instead of overwriting. If the writer flag was merely busy, it stays locked and writes at the next vsync.
- **Statistics**: the actual mode, refreshes per frame, and speed corrections are in `PlayerStatistics.sync`, the statistics OSD, and MCP `statistics` (see [Statistics](player-api.md#statistics)).

**Refresh rate.** Pacing belongs to the core. `FramePacing` computes a `FrameRateRange` (minimum, maximum, preferred) from the played frame rate and the display target's `refreshRateRange`. The played frame rate is `StreamSpec.pacingRate` (of the last segment with a Frame Graph) times `playback.rate`; `FrameRate` is rational, such as 24000/1001.

| Case | Preferred rate |
| --- | --- |
| `display-resample` with a whole number of refreshes per frame | Top rate divided by that number, so callbacks land on slots (23.976p on 120 Hz: 24 Hz) |
| `audio`, top rate within 1% of a whole multiple | The played frame rate, so each frame gets the same refreshes and the Render thread wakes once per frame (24p at 1.25x on 120 Hz: 30 Hz) |
| Anything else, including half-whole multiples | Top rate, over the full range |
| From a load or seek until `playbackRestart` | Top rate, over the full range (`FramePacing.Plan.restartRange`) |

The last case shows the first frame sooner: it waits less for a vsync, and with `CAMetalDisplayLink` on an M4 Max's 120 Hz display, drawing to screen takes about 42 ms at 120 Hz and 50 ms at 60 Hz (PERF-02). The presenter applies `Presenter.setFrameRateRange` as given (`CAMetalDisplayLink.preferredFrameRateRange`). When `refreshRateRange`, `playback.rate`, or `video.sync` changes, the range is computed again and handed over only if it differs; no pipeline is rebuilt.

**Frame selection** (Render thread, every vsync; `RenderLoop`'s parts are in [Threads and components](rendering.md#threads-and-components))

1. `DisplayTimebase` reads the clock once per vsync, which gives both the media time and whether the clock runs. The time is when this image will be on screen: the display link's `targetPresentationTimestamp` plus the measured presentation latency (`PresentationLatencyEstimator`, an exponential average of actual minus target time). While `display-resample` is locked, `DisplaySync` gives the time from the refresh grid instead.
2. `FrameScheduler` takes the newest frame with `pts <= t` through `FrameSelector` and counts skipped ones as dropped. A hysteresis of a quarter refresh interval at frame boundaries keeps the cadence from jittering. The first frame of a generation always shows for one vsync, even if the clock is past it, and the next vsync catches up. While locked, selection uses the grid's media time plus a bias chosen at lock and no hysteresis: the bias puts frame boundaries midway between slots, so each frame gets its fixed refreshes. Errors are measured against `pts`, so VFR and millisecond timestamps stay in sync. With a stopped clock and a forward step waiting, `FrameStepper` takes the next queued frame (see [Frame stepping](#frame-stepping)).
3. `DisplayPipeline` draws if the frame, plan, or overlay changed, or if the EDR headroom changed and the plan follows it. The presenter reports when the frame was really on screen, which corrects the presentation latency. A frame counts as late only when it is more than half a refresh later than that latency; a constant delay, such as a heavy plan always one refresh behind, is already compensated in step 1.
4. `VideoProgress` publishes the frame chosen (`shownFrame`, where frame stepping starts), displayed, drained, and in `PlaybackAtomics.videoLag(in:)` how long the frame on screen has outlasted its nominal duration with an empty queue.
5. When vsync stalls (an occluded window), the Render thread's fallback timer takes due frames by the clock, so decoding does not stop at the high water. Frames taken this way and never drawn count as hidden, not dropped.

**Start, seek, pause, playback speed**

- After a load or seek, the clock starts only once the new generation has both its first audio samples and its first video frame. Audio before the start point is trimmed; video shows its first frame meanwhile.
- When playback resumes after forward frame steps, audio is trimmed again to the resume point, and the time heard anchors the clock there.
- While paused, `rate` is 0 and the display link stops. A single frame is drawn only when the picture must change (seek, forward step, new display target or parameters). A Frame Graph stops once the `FrameQueue` is full.
- A change of `playback.rate` re-anchors the clock, and audio plays time-stretched at the same pitch. `AudioOutput.setRate` does not interrupt output (see [Playback speed](audio.md#playback-speed)).
- At the end of the stream, if audio ends first, `host` runs the clock on. If `display-resample` is locked, the display runs it on until video drains, then the clock goes back to `playback.rate`. When video ends, the last frame stays on screen.

## State machine and seeking

```
idle -> loading -> ready -> playing <-> paused
                   ready -> paused
playing -> ended
{ready, playing, paused, ended, seeking} -> seeking -> {ready, playing, paused}
any -> loading (load), idle (stop); any but idle -> error (fail)
```

- `PlaybackStateMachine` decides transitions. While seeking it also holds the state to return to (`seeking(resume:)`); `play` and `pause` during a seek change only that. `PlayerSession` checks the state first, so an invalid transition is a bug (`assertionFailure`). Each transition publishes `PlaybackState` (`FlowPlayerAPI`) as `playback.state`; failures become a `PlayerError` (see [Errors](player-api.md#errors)). After `shutdown()` the Commands are unregistered and no pipeline or thread is made.
- **Load** with media open first opens the new source and demuxer in the background (`MediaPipelineBuilder.open`). Only if that succeeds is the old media unloaded and the state `loading`; otherwise nothing changes (see [`load`](player-api.md#commands-and-properties)). Without media, `MediaPipelineBuilder.build` opens and builds in one go without returning to the main actor (PERF-02).
- **Seek** (`MediaPipeline.seek`) needs no synchronous waiting. In order:
    1. Publish the new generation, target, and landing point (`SeekLanding`) in one atomic (`SeekEpoch`), so no thread pairs one seek's generation with another's target.
    2. Hold the clock at the target (`SyncController.hold`).
    3. Ask the Demux thread to call `Demuxer.seek` (`DemuxStage.requestSeek`).
    4. Wake the decode threads and call `AudioOutput.flush`.

    Consumers drop old generations from their rings; the control plane never clears an SPSC ring, which keeps one producer and one consumer. A decoder's `flush` runs on its own data-plane thread.
- **Completion** of a load or seek (`RestartTracker`) needs one of these, plus started audio if playback should run:
    - the first frame of the generation was drawn;
    - the last frame was shown (`videoDrained`), such as after a seek to the end;
    - the first frame is queued, and there is no display pipeline or `displayWaitLimit` (0.1 s) has passed, as with a throttled display link.
- **State afterwards** follows `playback.paused`: `playing` if not paused; `paused` if paused, or still `ready` if it was `ready`. This also holds for seeks from `ended`.
- `SeekMode.keyframe` gives immediate previews while dragging; `.exact` decodes from the previous keyframe to the target on release.
- Relative seeks start from the target of a seek in progress (until `playbackRestart`), else from the position, so repeated arrow keys add up, as in mpv. Targets are clamped between 0 and the duration.
- **Unseekable media** (`Demuxer.isSeekable` is `false`: live streams, or sources read by offset that cannot seek, such as a server without range requests) sets `playback.seekable` to `false`:
    - `seek` and a backward `frame-step` throw `notSeekable` and playback goes on. Forward steps take only queued frames. The start position of `load`, and replaying with `play` after the end, have no effect.
    - The core never calls `Demuxer.seek`. When it must decode again (decoder switch, reset, audio format change), the new generation continues with the packets read next, each track from its next keyframe (`PacketRouter`), and the clock starts at its first frame. Switching subtitle tracks reads nothing again (see [Track selection](subtitles.md#track-selection)).
- An error thrown by `Demuxer.readPacket` or `seek` is not an end of stream. The Demux thread stops, and the control plane goes to `error` with `demuxFailed` and emits `endFile(.error)`. For decoder errors see [Decoding](#decoding).

### Frame stepping

`frame-step` (as in mpv; 1 or -1 frames, negative is backward) pauses, then shows the frame after or before the one on screen. Forward, the Render thread takes the next decoded frame from the `FrameQueue` without a seek. Backward seeks to the previous frame, as mpv does.

**Forward** (like mpv's `frame-step` in `mute` mode, but without starting audio):

- **Request**: the control plane adds one step to the current generation's count and starts vsync. `PlaybackAtomics.frameSteps` holds the requested count (written by the control plane) and the done count (written by the Render thread). Each shares one atomic with its generation and compares correctly across wraparound.
- **Limit**: at most 2 steps wait (the one in progress and the next). A held key steps at the key repeat rate without a backlog, so releasing it does not run on when decoding is slow.
- **Taking the frame**: the Render thread reads the request only while the clock is stopped, in `FrameStepper`, shared by vsync and `catchUp`. If a step waits and the next queued frame is of the current generation:
    1. Read the clock's version.
    2. Hold the clock at the frame's PTS with a wait-free write (`SyncController.stepped`) and record it as the generation's resume point.
    3. Only if that succeeds, take the frame (`FrameSelector.step`), publish `shownFrame`, select the overlay for that PTS (waking the Subtitle thread past `refillAt`), draw, and count the step done.

    A failed write means the control plane just wrote the clock. No frame is taken: a seek voids the step, `play` has cancelled it, and anything else is retried at the next vsync.
- **Waiting**: without a queued frame, the step waits and vsync keeps running until the decoder delivers one; decoding still refills to the high water while paused, and pushes do not wake the Render thread. If every frame of the generation was queued, the step completes on the last frame. Vsync then stops by the [idle](rendering.md#idle-and-stalls) rules (PERF-04).
- **Resume point**: clock, audio, and subtitles all continue from it. `PlaybackAtomics.startTime(of:)` prefers it over the generation's start, so the host driver starts a generation that never ran there. The Audio render thread reads one more atomic per callback and, when the resume point changes, trims to it again and anchors the clock there. Without this, audio would continue from where it paused and pull the clock back, freezing the picture for a few frames and playing audio already skipped.
- **Events**: the state stays `ready` or `paused`, with no `seeking`, `seek`, or `playbackRestart`, as in mpv. `PlaybackMonitor` starts polling before the request, since the Render thread may finish first, and publishes `playback.position` once the steps are done.
- **Cancelling**: `play` sets the requested count to the done count and plays from the frame on screen. A seek, decoding again, or a load starts a new generation, which voids waiting steps.
- **When the next frame cannot be read**: paused audio takes no samples, so its packets fill the ring (1024 per track by default, about 20 s of AAC) and the Demux thread stops. If a step waits while the frame queue (and the Frame Graph's root queue) and the video packets are empty and the audio ring is full, the step becomes a seek. This check cannot see a packet being decoded, whose frame the Render thread may still take. The control plane therefore cancels the waiting steps, waits for the Render thread to finish its current vsync or `catchUp`, and seeks from the frame on screen only if a step is still not done.

**By seeking** (backward, and forward in the case above): seeks to the frame before or after the one on screen. It goes through `seeking` and emits `seek` (with the PTS of the frame on screen as target) and `playbackRestart`, so audio, subtitles, and position follow.

- **Frame on screen**: whenever the Render thread chooses a new frame (vsync, `catchUp`, or a forward step), it stores the generation and PTS together in `PlaybackAtomics.shownFrame`, without locks or allocation. The control plane uses the current generation's. If the Render thread has not chosen one yet (a throttled display link), it uses the first frame queued, which shows next while paused. If the generation has no frame at all, an older one is still on screen, and it uses that. Working from PTS rather than frame rate also steps VFR correctly.
- **Landing point**: `SeekEpoch` carries a `SeekLanding`, which says which frame shows first and where the clock starts. `SeekLandingFilter`, in front of `FrameQueueWriter`, filters by PTS. For a step the clock holds at the PTS of the frame shown, not at the target.
    - **Next** (`frameAfter`): holds back the latest frame at or before the target and drops it when the first later frame arrives. At the last frame none does, so the held frame shows when decoding ends (as mpv's hr-seek past the end).
    - **Previous** (`frameBefore`): holds back the latest frame before the target and sends it when the first frame at or after the target arrives. At the first frame nothing is held, so the frame on screen shows again. `Demuxer.seek` gets that PTS minus 1 ns, so that a keyframe on screen still makes it start from the one before.
    - The demuxer always seeks with `.exact`, so decoding starts from an earlier keyframe.
- **Decoding again** (decoder switch, reset, format change) before `playbackRestart`: the clock may still be at the target rather than at the landing frame, and an exact seek to the position would return to the original frame. `MediaPipeline.restartDecoding` therefore repeats the seek with the same target and landing. After a forward step the held clock is the position, so an exact seek to it is enough.

**Only pauses**, without stepping: during a seek (including the previous backward step, so a held key steps at decoding speed); forward when `ended` or at the last frame (every frame queued and the `FrameQueue` empty); and without video, including when there is no presenter, as video is then not decoded.

## Presenter

The `Presenter` protocol belongs to the core. A presenter reports:

- the display target (`DisplayTarget`): size, Retina scale (pixels per point), range of refresh rates, the most EDR headroom the screen can reach, and what it can output (`OutputCapability`);
- the timing and current EDR headroom of each vsync (`VSyncTiming`);
- when each frame was really on screen.

GPU resources for drawing belong to the paired `DisplayRuntime` (see [Runtime interface](rendering.md#runtime-interface)). `DisplayTarget` describes only the screen. `DisplayPlan.Output` decides drawable size, format, and color, and the core passes it to `Presenter.apply` once a new plan's pipeline is built (see [Output color](rendering.md#output-color)).

When the target changes, the presenter notifies `FlowEngine`, which recompiles the Display Graph and keeps the pipeline if the `DisplayPlan` is the same. The refresh rate is not part of the plan and only changes the `FrameRateRange` (see [Clock and A/V sync](#clock-and-av-sync)).

Implementations in `FlowMetal`:

- **`MetalLayerPresenter`** is the default: a `CAMetalLayer` driven by a `CAMetalDisplayLink` on the Render thread, or by a timer until the first frame is drawn (see [Threads and components](rendering.md#threads-and-components)). `DisplayTarget.headroom` is the screen's `maximumPotentialExtendedDynamicRangeColorComponentValue`. The current headroom, which follows brightness, is `maximumExtendedDynamicRangeColorComponentValue`; it is updated when screen parameters change and travels with each vsync, and never changes the plan. The output capability is `OutputCapability.compositor`. `apply` sets the drawable size (see [How window size affects scaling](rendering.md#how-window-size-affects-scaling)), color space, pixel format, HDR metadata, tone mapping, and EDR.
- **`OffscreenPresenter`** renders into IOSurfaces with a virtual vsync and needs no window. It is `@_spi(Benchmark)`, for Benchmarks to register themselves (see [Infrastructure](../benchmark.md#infrastructure)). Made with `init(size:pixelFormat:)` it has no vsync, and the caller renders directly, for tests and micro benchmarks.

## Thumbnails

The preview while hovering over the seek bar (PLAY-06), from `PlayerAPI.thumbnail(at:maxSize:)`. The core runs a separate thumbnail pipeline that shares nothing with playback and adds no work to its hot path.

- **Result**: the keyframe at or before `time`, fitted into `maxSize` pixels at the display aspect ratio, including `video.rotate`. `VideoThumbnail` has the keyframe's PTS, the size, and opaque `contents`: an IOSurface tagged with its color space, set as `CALayer.contents` without a copy. `FlowPlayerAPI` does not import IOSurface, as with `PresentationSurface`.
- **No result**: `nil` without video, with `window.thumbnails` off, on failure, or when the media is unloaded while the request waits or runs. A request replaced by a newer one, or cancelled by its caller while waiting, throws `CancellationError`.
- **Isolation**: `ThumbnailService` (main actor) opens its own `MediaSource`, `Demuxer` (video track only), video decoder, and image renderer on `Flow.Thumbnail` at the first request. No component, queue, thread, or GPU queue is shared with playback.
    - The `ImageRuntime` is chosen first, and the decoder negotiates against its `acceptedPixelFormats` (see [Decoding](#decoding)). `VideoDecoderFactory.makeBackground` creates the decoder; it defaults to `make`, and VideoToolbox does not mark the session real-time, so playback's session goes first.
    - `ImageRuntime.makeImageRenderer()` creates an `ImageRenderer`, whose `render(_:plan:)` draws a `DisplayPlan` into a new IOSurface and waits for the GPU. The one from `Metal4DisplayRuntime` has its own command queue, residency set, and uniforms, and shares pipeline states and `DisplayEncoder` with playback. It is not counted in `FlowMetrics`, which measures only playback.
- **Keyframes only**: after `seek(.keyframe)` it reads up to the video track's first keyframe (at most 256 packets), gets one frame with `decode` and `drain`, then calls `flush`. Later frames are neither read nor decoded.
- **Color**: the Display Graph is compiled for `OutputCapability.sdr`: 8-bit SDR, with HDR tone mapped by the graph (see [Built-in steps](rendering.md#built-in-steps) and [Output color](rendering.md#output-color)). Color adjustments are not applied.
- **Throttling**: one request runs at a time, and only the newest one waits. A running request always finishes and fills the cache, even if its caller cancelled. `FlowUI` rounds the hover position to whole points, so the same point is not requested twice.
- **Cache**: keyed by keyframe PTS. A keyframe already cached is not decoded again, and a time already requested reads no file. The limit is `EngineConfiguration.thumbnailCacheBytes` (16 MiB by default), dropping the least recently used first. A new size or `video.rotate` clears it.
- **Lifecycle**: requests are accepted once `load` completes. Unloading answers the waiting request with `nil`, clears the cache, cancels a read in progress (see [Interruption](#interruption)), and releases the components on `Flow.Thumbnail`. After `thumbnailIdleTimeout` (10 s by default) without requests, the decoder, demuxer, and renderer are released; the cache stays until the media changes, and the next request opens the components again. Turning `window.thumbnails` off releases everything at once. Until the first request, no component, thread, or GPU resource exists.
- **Observability**: one `Thumbnail` signpost interval per request (reading, decoding, drawing).
