/// Queue depths and timing knobs; defaults favor low memory for the Minimal player.
///
/// Each high water has a low water below it: a thread that filled its queue sleeps until the level drops to the low
/// water, then refills in one burst. Bursts wake each thread and the decoder service less often than one item per wakeup
/// (docs/architecture/engine.md#batched-wakeups).
public struct EngineConfiguration: Sendable, Hashable {
    /// Decoded frames queued plus frames inside the decoder (`VideoDecoder.framesInFlight`) before `decode` calls
    /// pause; the `FrameQueue` holds it plus a decoder's `outputDelay` (`VideoFrameBudget`).
    public var videoFrameHighWater = 5
    /// Decoded frames queued at or below which `decode` calls resume after the high water; must be below
    /// `videoFrameHighWater`.
    public var videoFrameLowWater = 2
    /// Packet ring slots per track; bounds container interleaving.
    public var packetCapacity = 1024
    /// Packets queued per track before the Demux thread pauses.
    public var packetReadahead = 64
    /// Packets left in a track's ring at or below which the Demux thread resumes; must be below `packetReadahead`.
    public var packetLowWater = 32
    /// PCM buffered before audio `decode` calls pause, in seconds.
    public var audioHighWater = 0.5
    /// PCM left at or below which audio `decode` calls resume, in seconds; must be below `audioHighWater`.
    public var audioLowWater = 0.25
    /// Extra PCM space for one packet's output beyond the high water, in seconds.
    public var audioHeadroom = 0.5
    /// Packet ring slots of the subtitle track; subtitle packets are decoded as soon as they arrive.
    public var subtitlePacketCapacity = 256
    /// Overlays the Subtitle thread renders ahead of the Render thread (docs/architecture/subtitles.md#overlay-queue).
    public var overlayCapacity = 8
    /// Overlays left at or below which taking one wakes the Subtitle thread; must be below `overlayCapacity`.
    public var overlayLowWater = 2
    /// How far past the clock the Subtitle thread renders, in seconds.
    public var overlayLookahead = 0.5
    /// Languages (canonical BCP 47, as `Locale.preferredLanguages`), most preferred first, that pick the subtitle track a load plays
    /// (docs/architecture/subtitles.md#track-selection); empty picks by the default flag only.
    public var subtitleLanguages: [String] = []
    /// `playback.position` refresh while playing, in seconds.
    public var positionInterval = 0.25
    /// Polling interval while waiting for the first frame or audio after load and seek, in seconds.
    public var startupPollInterval = 0.005
    /// Longest wait for the display to draw the first frame of a load or seek before it completes anyway, in seconds.
    public var displayWaitLimit = 0.1
    /// Memory seek bar thumbnails keep, in bytes (docs/architecture/engine.md#thumbnails).
    public var thumbnailCacheBytes = 16 << 20
    /// Seconds without a thumbnail request before the thumbnail decoder and its media are released.
    public var thumbnailIdleTimeout = 10.0
    /// Seconds the Frame Graph's segments may take for a generation's first frame, which may include evaluating a
    /// script, before the one running is bypassed; not counting the wait for decoded frames. Also each `makeSegment`,
    /// past which the segment is left out and the load or rebuild goes on without it. Far above what was measured
    /// (VapourSynth evaluates simple scripts in 1–50 ms), as heavy scripts such as QTGMC may take seconds on a slow Mac.
    public var frameGraphFirstFrameTimeout = 10.0
    /// As `frameGraphFirstFrameTimeout`, for each later frame: a hung or far too slow segment, not one that only drops
    /// frames (VapourSynth at 4K, copies included: at most about 5 ms).
    public var frameGraphFrameTimeout = 1.0
    /// How far a Frame Graph reads ahead of the display, in seconds of its output, to absorb its segments' jitter
    /// (docs/architecture/rendering.md#frame-graph); within `frameGraphPrereadBytes`, never below `videoFrameHighWater`
    /// frames.
    public var frameGraphPrereadSeconds = 0.5
    /// Most bytes of a Frame Graph's output frames its read-ahead holds: about 10 frames of 4K 10-bit 4:2:0.
    public var frameGraphPrereadBytes = 256 << 20

    public init() {}

    /// Broken constraints, empty when valid; `PlayerSession` rejects a configuration that has any.
    public var violations: [String] {
        var result: [String] = []
        if !(0..<videoFrameHighWater).contains(videoFrameLowWater) {
            result.append("videoFrameLowWater \(videoFrameLowWater) must be in 0..<videoFrameHighWater \(videoFrameHighWater)")
        }
        if !(0..<packetReadahead).contains(packetLowWater) {
            result.append("packetLowWater \(packetLowWater) must be in 0..<packetReadahead \(packetReadahead)")
        }
        if packetReadahead > packetCapacity {
            result.append("packetReadahead \(packetReadahead) must not exceed packetCapacity \(packetCapacity)")
        }
        if !(audioLowWater >= 0 && audioLowWater < audioHighWater) {
            result.append("audioLowWater \(audioLowWater) must be in 0..<audioHighWater \(audioHighWater)")
        }
        if !(0..<overlayCapacity).contains(overlayLowWater) {
            result.append("overlayLowWater \(overlayLowWater) must be in 0..<overlayCapacity \(overlayCapacity)")
        }
        if !(overlayLookahead > 0) {
            result.append("overlayLookahead \(overlayLookahead) must be positive")
        }
        if !(frameGraphPrereadSeconds > 0 && frameGraphPrereadBytes > 0) {
            result.append("frameGraphPrereadSeconds \(frameGraphPrereadSeconds) and frameGraphPrereadBytes \(frameGraphPrereadBytes) must be positive")
        }
        if !(frameGraphFirstFrameTimeout > 0 && frameGraphFrameTimeout > 0) {
            result.append("frameGraphFirstFrameTimeout \(frameGraphFirstFrameTimeout) and frameGraphFrameTimeout \(frameGraphFrameTimeout) must be positive")
        }
        return result
    }
}
