import Benchmark
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import VideoToolbox

/// One Playback benchmark (docs/benchmark.md#scenarios-and-corpus): one usage state of the shipped player, offscreen. Each
/// iteration is one run in its own process (`Iteration`): fresh player, warmup, operations, measured window.
public struct Scenario: Sendable {
    /// Player control between warmup and the measured window, or after it.
    enum Operation: Sendable {
        case play
        case pause
        /// Seeks to the given time before the end, exactly.
        case seekFromEnd(Duration)
        /// Waits for the end of file (`PlayerEvent.endFile`).
        case waitUntilEnded
        /// Lets the player go idle, e.g. past the GPU idle that releases driver memory.
        case settle(Duration)
        /// Fails the run unless frames are presented again within the duration, e.g. after `play`.
        case expectFrames(within: Duration)
    }

    /// What the measured window holds.
    enum Measure: Sendable {
        /// The state after `operations`, for the duration.
        case steady(Duration)
        /// Player creation, load, and the first frame (PERF-02 engine part); `warmup` and `operations` are unused.
        case open
        /// Exact seeks by each offset in turn, like the arrow keys, playing `interval` after each.
        case seeks([Duration], interval: Duration)
        /// Sets `modules.disabled` to each value in turn at playback positions `start`, `start + interval`, …, and plays
        /// to the position `interval` after the last.
        case reselections([[String]], start: Duration, interval: Duration)
    }

    /// A node of `render.frame-nodes`.
    enum FrameNode: Sendable {
        /// Of a Frame Graph runtime whose segment forwards its input frames (`MockFrameRuntime`).
        case forward
        /// `InvertFilterNode`, in a Metal 4 segment.
        case invert
        /// `BlendFilterNode` to 59.94 fps, in a Metal 4 segment.
        case interpolate
    }

    public var name: String
    /// A `Corpus/corpus.json` id.
    var corpus: String
    /// `FlowModules.all` modules by id.
    var modules = Scenario.minimal
    /// Property values set before loading, e.g. a color adjustment.
    var properties: [String: PropertyValue] = [:]
    /// `InvertNode`s at `main`, registered after the modules (docs/benchmark.md#scenarios-and-corpus).
    var invertNodes = 0
    /// The one node of `render.frame-nodes`, its type registered after the modules (docs/benchmark.md#scenarios-and-corpus).
    var frameNode: FrameNode?
    /// The offscreen display's size.
    var outputSize = PixelSize(width: 1920, height: 1080)
    /// The offscreen display's EDR headroom; 1 = SDR.
    var headroom = 1.0
    /// The offscreen display's fixed refresh rate in Hz, independent of the machine's screen.
    var refreshRate = 60.0
    var warmup: Duration
    var measure: Measure
    public var runs = 5
    /// Run after warmup, before the measured window.
    var operations: [Operation] = []
    /// Run after the measured window; not measured.
    var operationsAfter: [Operation] = []
    /// Must equal the baseline exactly (docs/benchmark.md#metrics).
    var deterministic: [BenchmarkMetric] = []
    /// Allowed median regression against the baseline, percent; overrides `PlaybackMetrics.gated`.
    var relativeRegression: [BenchmarkMetric: Double] = [:]
    /// `PlaybackMetrics.gated` metrics not compared with the baseline, e.g. CPU near 0 where any change is a large
    /// percentage; `Thresholds/` budgets still apply.
    var ungated: [BenchmarkMetric] = []
    /// Plays AV1 in hardware, so it is skipped without an AV1 decoder.
    var needsAV1Hardware = false

    /// Why the scenario cannot run on this machine. Computed for the benchmark side only: a worker finds its scenario in
    /// `all` and must not start VideoToolbox before its measured start.
    public var skipReason: String? {
        needsAV1Hardware && !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? "no AV1 hardware decoder" : nil
    }
}

extension Scenario {
    /// Every module of the Minimal player (docs/benchmark.md#abstraction-tax).
    static let minimal = ["file", "ffmpeg", "videotoolbox", "avaudio", "metal"].map { "dev.lanstar.flow." + $0 }
    /// Minimal decoding in software.
    static let withoutVideoToolbox = minimal.filter { $0 != "dev.lanstar.flow.videotoolbox" }
    /// Data-plane threads (docs/architecture/engine.md#thread-model), reported on their own; the rest sum into
    /// `threads.other`. Audio render is Core Audio's IO thread.
    static let engineThreads = [
        "Flow.Demux", "Flow.VideoDecode", "Flow.AudioDecode", "Flow.Subtitle", "Flow.Render", "com.apple.audio.IOThread.client",
    ]
    /// Other processes sampled by name: hardware decode runs in `VTDecoderXPCService` (docs/benchmark.md#cpu).
    static let externalProcesses = ["VTDecoderXPCService"]

    /// Common content: a film encode, 3:2 cadence on the 60 Hz offscreen display.
    static let film = "gen-1080p24-h264"
    /// 119.88 fps, as frame interpolation makes of 23.976p for a 120 Hz display.
    static let interpolated = "gen-1080p120-h264"
    /// Heaviest content: PERF-01.
    static let hdr = "gen-2160p60-hevc10-hdr10"
    /// `film` with a default subtitle track, a cue every 2 s.
    static let filmSubtitles = "gen-1080p24-h264-subtitles"
    /// `film` in Matroska with the same cues as an ASS track.
    static let filmMatroskaASS = "gen-1080p24-h264-mkv-ass"
    /// `film` in MPEG-TS.
    static let filmTS = "gen-1080p24-h264-ts"
    /// `film` with AC-3 5.1 instead of AAC stereo.
    static let filmAC3 = "gen-1080p24-h264-ac3"
    /// Intra-only 4:2:2 10-bit, which VideoToolbox converts from its 16-bit layout.
    static let proRes = "gen-1080p24-prores"
    /// `film`'s content as AV1.
    static let av1 = "gen-1080p24-av1"
    /// `av1` with film grain synthesis.
    static let av1Grain = "gen-1080p24-av1-grain"

    typealias Metric = PlaybackMetrics

    /// Zero-copy counters and pass-count consistency while playing (docs/benchmark.md#structural-metrics).
    static let playingDeterministic: [BenchmarkMetric] =
        [FlowMetrics.Counter.cpuPixelAccess, .gpuCopy, .surfaceAlloc, .poolMiss].map(Metric.counter)
            + [Metric.passCount, Metric.passCountMismatch, Metric.surfaceMismatches]
    /// `playingDeterministic` without the pools' counters.
    static let retimedDeterministic = playingDeterministic.filter { metric in
        ![FlowMetrics.Counter.surfaceAlloc, .poolMiss].map(Metric.counter).contains(metric)
    }
    /// Nothing renders, submits, allocates, or runs on engine threads while paused or ended (PERF-04).
    static let idleDeterministic: [BenchmarkMetric] =
        FlowMetrics.Counter.allCases.map(Metric.counter)
            + [Metric.vsyncs, Metric.engineThreadsCPUMicroseconds, Metric.engineThreadsMallocs]
    static let idleCPU = [Metric.cpuPercentX100, Metric.totalCPUPercentX100]

    /// One scenario per usage state, for measured metrics only; structural invariants belong in
    /// `FlowCompositionTests.StructureTests` (docs/benchmark.md#structural-metrics).
    public static let all: [Scenario] = [
        // PERF-02 engine part on the heaviest clip: module activation to the first frame, in process (no app launch).
        Scenario(name: "open-2160p60-hevc-hdr10", corpus: hdr, warmup: .zero, measure: .open, runs: 10),
        // Minimal: only the modules playback needs; measures the abstraction tax (docs/benchmark.md#abstraction-tax).
        playing("play-1080p24-h264", film, relativeRegression: [Metric.instructionsPerFrame: 2]),
        // Minimal with the audio clock choosing frames instead of display-resample (video.sync): the control for its cost
        // (docs/benchmark.md#feature-cost).
        playing("play-1080p24-h264-sync-audio", film, properties: ["video.sync": .string("audio")]),
        // display-resample on 120 Hz (docs/architecture/engine.md#clock-and-av-sync): 5 refreshes per frame, the link at
        // 24 Hz. The warmup covers the 1 s hold before locking; 20 s windows so `cadenceBreaks` sees what the audio clock
        // would repeat.
        playing("play-1080p24-h264-120hz", film, refreshRate: 120, duration: .seconds(20)),
        // Frame interpolation's output: 1 refresh per frame, where the audio clock repeats one every ~8 s.
        playing("play-1080p120-h264-120hz", interpolated, refreshRate: 120, duration: .seconds(20)),
        // Subtitles drawn by libass and blended in the one pass (SUB-02): same pass count as Minimal. Overlays are drawn on
        // the CPU and their surfaces come and go with cue sizes, so only the video's zero-copy is gated.
        playing(
            "play-1080p24-h264-movtext", filmSubtitles,
            modules: minimal + ["dev.lanstar.flow.libass"],
            deterministic: [Metric.counter(.gpuCopy), Metric.passCount, Metric.passCountMismatch, Metric.surfaceMismatches]
        ),
        // Matroska demuxing and an ASS track (PLAY-04, SUB-02) against the MP4 and mov_text above.
        playing(
            "play-1080p24-h264-mkv-ass", filmMatroskaASS,
            modules: minimal + ["dev.lanstar.flow.libass"],
            deterministic: [Metric.counter(.gpuCopy), Metric.passCount, Metric.passCountMismatch, Metric.surfaceMismatches]
        ),
        // MPEG-TS (PLAY-04): Annex B rewritten to length prefixes on the Demux thread, ADTS AAC, against Minimal.
        playing("play-1080p24-h264-ts", filmTS),
        // AC-3 5.1 (PLAY-16's PCM fallback): libavcodec decodes it and libswresample downmixes to stereo, against AAC.
        playing("play-1080p24-h264-ac3", filmAC3),
        // A display node at `main` (VID-03): the picture to `MAIN`, the node in a pass of its own, then `scale` to the
        // target; three passes against Minimal's one.
        playing("play-1080p24-h264-invert-node", film, invertNodes: 1),
        // A Frame Graph segment that forwards its input (VID-08): the decoder writes the root queue and the Frame Graph's
        // task pulls the segment into the frame queue; the Frame Graph's own cost against Minimal.
        playing("play-1080p24-h264-frame-node", film, frameNode: .forward),
        // A Metal 4 segment (VID-08): one dispatch per plane into the segment's own buffers, a command buffer per frame;
        // against the segment above that forwards its input.
        playing("play-1080p24-h264-metal-frame-node", film, frameNode: .invert),
        // Frame interpolation (AI-04) to 59.94 fps on the 60 Hz display, by the simplest interpolator: the segment's window
        // and times, one output in five an input frame passed on, and 30 frames of read-ahead; against the segment above.
        // A few of the read-ahead's buffers are still new to the display in the window, so pool misses are recorded only.
        playing("play-1080p24-h264-interpolation", film, frameNode: .interpolate, deterministic: retimedDeterministic),
        // A FlowEffects scaler (VID-04, PIPE-06): `film` upscaled to a 4K display by `render.scale=auto`, Lanczos in
        // sigmoid light. Two passes: the picture into sigmoid light, then the scaler as the fetch of the pass back to the
        // target.
        playing(
            "play-1080p24-h264-lanczos-4k", film,
            modules: minimal + ["dev.lanstar.flow.effects"],
            properties: ["render.scale": .string("auto")],
            outputSize: PixelSize(width: 3840, height: 2160)
        ),
        // `film` without VideoToolbox: libavcodec decodes in software (PLAY-04), writing each frame on the CPU.
        playing(
            "play-1080p24-h264-sw", film,
            modules: withoutVideoToolbox,
            deterministic: playingDeterministic.filter { $0 != Metric.counter(.cpuPixelAccess) }
        ),
        // AV1 on VideoToolbox (chips with an AV1 decoder, M3 on), as Minimal plays it; against play-1080p24-h264.
        av1Hardware,
        // AV1 without VideoToolbox (PLAY-04): dav1d decodes in software on its own threads, writing each frame on the CPU;
        // against play-1080p24-h264-sw. The keyframe stays a reference for its whole 10 s GOP, so its buffer comes back to
        // the display once per GOP, 240 frames, before the texture cache drops it as stale.
        playing(
            "play-1080p24-av1-sw", av1,
            modules: withoutVideoToolbox + ["dev.lanstar.flow.dav1d"],
            deterministic: playingDeterministic.filter { $0 != Metric.counter(.cpuPixelAccess) }
        ),
        // The same with film grain, which dav1d applies on the CPU into another buffer per frame. One comes back after the
        // cache dropped it: one pool miss (three plane textures) in the window, exactly.
        playing(
            "play-1080p24-av1-sw-grain", av1Grain,
            modules: withoutVideoToolbox + ["dev.lanstar.flow.dav1d"],
            deterministic: playingDeterministic.filter { $0 != Metric.counter(.cpuPixelAccess) }
        ),
        // PERF-01.
        playing("play-2160p60-hevc-hdr10", hdr),
        // The graph's tone mapping (render.tonemap): BT.2390 to an EDR display's headroom into rgba16Float extended
        // linear Display P3, fused into the one pass; the compositor does no tone mapping.
        playing("play-2160p60-hevc-hdr10-bt2390", hdr, properties: ["render.tonemap": .string("bt2390")], headroom: 4),
        // ProRes: no reordering, every frame a keyframe, about 4× the H.264 clip's bitrate.
        playing("play-1080p24-prores", proRes),
        // PERF-04 on the heaviest clip: paused for 10 s after the GPU went idle.
        idling(
            "paused-2160p60-hevc-hdr10", hdr,
            operations: [.pause, .settle(.milliseconds(1500))],
            operationsAfter: [.play, .expectFrames(within: .seconds(1))]
        ),
        // At the end the last frame stays (docs/architecture/engine.md#clock-and-av-sync) and every engine thread sleeps
        // (docs/benchmark.md#pause-first-frame-and-pacing).
        idling(
            "ended-1080p24-h264", film,
            warmup: .seconds(1),
            duration: .seconds(5),
            operations: [.seekFromEnd(.seconds(1)), .waitUntilEnded, .settle(.milliseconds(1500))]
        ),
        // Arrow keys back and forth; targets cross keyframes up to 10 s apart. Seeks may refill the decoder pool, so
        // `surfaceAlloc` and `poolMiss` are not gated.
        Scenario(
            name: "seek-1080p24-h264",
            corpus: film,
            warmup: .seconds(3),
            measure: .seeks(Array(repeating: [.seconds(5), .seconds(-5)], count: 5).flatMap(\.self), interval: .seconds(1)),
            deterministic: [FlowMetrics.Counter.cpuPixelAccess, .gpuCopy].map(Metric.counter)
                + [Metric.passCountMismatch, Metric.surfaceMismatches],
            relativeRegression: [Metric.totalInstructionsPerFrame: 6]
        ),
        // The same with frame interpolation (AI-04): the segment does not draw the outputs before the target, up to 10 s
        // of video at 59.94 fps (docs/architecture/modules.md#metal).
        Scenario(
            name: "seek-1080p24-h264-interpolation",
            corpus: film,
            frameNode: .interpolate,
            warmup: .seconds(3),
            measure: .seeks(Array(repeating: [.seconds(5), .seconds(-5)], count: 5).flatMap(\.self), interval: .seconds(1)),
            deterministic: [FlowMetrics.Counter.cpuPixelAccess, .gpuCopy].map(Metric.counter)
                + [Metric.passCountMismatch, Metric.surfaceMismatches],
            relativeRegression: [Metric.totalInstructionsPerFrame: 6]
        ),
        // Module reselection while playing (docs/architecture/modules.md#enabling-and-disabling): VideoToolbox off and on, so the
        // video decoder switches to libavcodec and back, each decoding from the previous keyframe to the position. Switches
        // at 5.5–12.5 s, up to 0.25 s later as `playback.position` is published every 0.25 s, stay over 1 s from the
        // keyframes at 4.2 and 14.1 s, so each decodes a fixed span. Software decode writes on the CPU and the pools
        // refill, so only `gpuCopy` of the counters is gated.
        Scenario(
            name: "reselect-1080p24-h264",
            corpus: film,
            warmup: .seconds(5),
            measure: .reselections(
                Array(repeating: [["dev.lanstar.flow.videotoolbox"], []], count: 3).flatMap(\.self),
                start: .milliseconds(5500),
                interval: .milliseconds(1400)
            ),
            deterministic: [Metric.counter(.gpuCopy), Metric.passCountMismatch, Metric.surfaceMismatches]
        ),
    ]

    /// Steady playback.
    static func playing(
        _ name: String, _ corpus: String,
        modules: [String] = minimal,
        properties: [String: PropertyValue] = [:],
        invertNodes: Int = 0,
        frameNode: FrameNode? = nil,
        outputSize: PixelSize = PixelSize(width: 1920, height: 1080),
        headroom: Double = 1,
        refreshRate: Double = 60,
        duration: Duration = .seconds(10),
        deterministic: [BenchmarkMetric] = playingDeterministic,
        relativeRegression: [BenchmarkMetric: Double] = [:]
    ) -> Scenario {
        Scenario(
            name: name,
            corpus: corpus,
            modules: modules,
            properties: properties,
            invertNodes: invertNodes,
            frameNode: frameNode,
            outputSize: outputSize,
            headroom: headroom,
            refreshRate: refreshRate,
            warmup: .seconds(3),
            measure: .steady(duration),
            deterministic: deterministic,
            relativeRegression: relativeRegression
        )
    }

    /// Skipped without an AV1 hardware decoder, where nothing in Minimal decodes AV1. VideoToolbox's pool sometimes adds a
    /// buffer in the window (14 or 15 surfaces, M4 Max), so pool misses and surface allocations have budgets only.
    static var av1Hardware: Scenario {
        let pool = [FlowMetrics.Counter.poolMiss, .surfaceAlloc].map(Metric.counter)
        var scenario = playing("play-1080p24-av1", av1, deterministic: playingDeterministic.filter { !pool.contains($0) })
        scenario.needsAV1Hardware = true
        return scenario
    }

    /// A state where nothing should run (PERF-04), reached by `operations`.
    static func idling(
        _ name: String, _ corpus: String, warmup: Duration = .seconds(3), duration: Duration = .seconds(10),
        operations: [Operation], operationsAfter: [Operation] = []
    ) -> Scenario {
        Scenario(
            name: name,
            corpus: corpus,
            warmup: warmup,
            measure: .steady(duration),
            operations: operations,
            operationsAfter: operationsAfter,
            deterministic: idleDeterministic,
            ungated: idleCPU
        )
    }
}
