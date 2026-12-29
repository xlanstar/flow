/// Counters a display runtime keeps for its connection to a presenter (`DisplayConnection.statistics`), read through
/// `PlayerStatistics.display` (docs/architecture/player-api.md#statistics).
public struct DisplayCounters: Sendable, Equatable {
    /// Frames handed to the GPU.
    public var framesSubmitted: UInt64
    /// `render` calls that drew nothing, e.g. no drawable or every in-flight slot busy.
    public var framesSkipped: UInt64
    /// Passes encoded across all frames.
    public var passesEncoded: UInt64
    /// Frames of `framesSubmitted` that only redrew a new overlay over the kept output (`DisplayPlan.redrawPasses`).
    public var framesRedrawn: UInt64
    /// Passes encoded for the latest frame; equals `PlayerStatistics.planPassCount`, or `planRedrawPassCount` after a
    /// redraw (docs/benchmark.md#pass-count).
    public var lastPassCount: Int
    /// Highest number of frames in flight on the GPU.
    public var maxInFlight: Int
    /// GPU time of the latest measured frame, in nanoseconds.
    public var lastGPUTime: UInt64
    /// Sum of GPU time over the `gpuFrames` measured frames, in nanoseconds.
    public var totalGPUTime: UInt64
    /// Completed frames whose GPU time the runtime measured. Unlike `framesSubmitted`, possibly a sample: a runtime may
    /// measure every frame only while `DisplayConnection.statistics` is being read (docs/architecture/player-api.md#statistics).
    public var gpuFrames: UInt64
    /// Measured frames the GPU reported an error for; frames not measured report none.
    public var gpuErrors: UInt64
    /// Decoded surfaces the runtime holds GPU views of (docs/benchmark.md#memory).
    public var decodedSurfaces: Int
    /// Allocation size of `decodedSurfaces`, each surface once.
    public var decodedSurfaceBytes: Int
    /// Highest `decodedSurfaces`.
    public var maxDecodedSurfaces: Int
    /// Frames whose sampled textures were not views of the decoded IOSurface (docs/benchmark.md#zero-copy).
    public var surfaceMismatches: UInt64

    public init(
        framesSubmitted: UInt64 = 0,
        framesSkipped: UInt64 = 0,
        passesEncoded: UInt64 = 0,
        framesRedrawn: UInt64 = 0,
        lastPassCount: Int = 0,
        maxInFlight: Int = 0,
        lastGPUTime: UInt64 = 0,
        totalGPUTime: UInt64 = 0,
        gpuFrames: UInt64 = 0,
        gpuErrors: UInt64 = 0,
        decodedSurfaces: Int = 0,
        decodedSurfaceBytes: Int = 0,
        maxDecodedSurfaces: Int = 0,
        surfaceMismatches: UInt64 = 0
    ) {
        self.framesSubmitted = framesSubmitted
        self.framesSkipped = framesSkipped
        self.passesEncoded = passesEncoded
        self.framesRedrawn = framesRedrawn
        self.lastPassCount = lastPassCount
        self.maxInFlight = maxInFlight
        self.lastGPUTime = lastGPUTime
        self.totalGPUTime = totalGPUTime
        self.gpuFrames = gpuFrames
        self.gpuErrors = gpuErrors
        self.decodedSurfaces = decodedSurfaces
        self.decodedSurfaceBytes = decodedSurfaceBytes
        self.maxDecodedSurfaces = maxDecodedSurfaces
        self.surfaceMismatches = surfaceMismatches
    }
}
