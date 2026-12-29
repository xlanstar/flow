import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Synchronization

/// One loaded media, made by `MediaPipelineBuilder`: the seek generation, the clock through its `SyncController`, and
/// playback control (seek, transport, rate and volume, progress) over its stages, each running a data-plane thread. Owned by the control plane;
/// what changes a stage (decoder fallback, format change, subtitle switch, reselection) runs in `commands`.
final class MediaPipeline {
    let url: URL
    let duration: MediaTime?
    /// `Demuxer.isSeekable`: otherwise the session refuses seeks.
    let isSeekable: Bool
    /// The demuxer's tracks, for `playback.tracks`.
    let tracks: [Track]
    /// `Track.index` of the video and audio tracks playing.
    let playingTracks: [Int]
    /// `mediaSource` and `demuxer`; the tracks report the rest.
    private let opened: ActiveComponents
    /// What opening the media tried; the session updates it when opening it again chose the same.
    var openCandidates: OpenCandidates

    private let shared: PlaybackAtomics
    private let sync: SyncController
    private let demux: DemuxStage
    /// `nil` without a decoded video track.
    let video: VideoTrackPlayback?
    /// `nil` without an audio track that plays.
    let audio: AudioTrackPlayback?
    /// The subtitle track; its overlays and number are for the display and `sub.track`.
    let subtitles: SubtitlePlayback
    /// Decoder fallbacks, format changes, subtitle switches, and reselections, one at a time.
    let commands = PipelineCommandQueue()
    /// `audio.passthrough` on and `playback.rate` 1 (docs/architecture/audio.md#passthrough); the audio track follows it
    /// in `commands`.
    var audioPassthrough: Bool
    private let stages: [any PipelineStage]
    /// The clock's version right after the last seek's hold; a paused seek writes the clock no more after it
    /// (`PausedSeekTests`).
    private(set) var seekHoldVersion: ClockVersion?

    init(
        url: URL,
        isSeekable: Bool,
        audioPassthrough: Bool,
        tracks: [Track],
        opened: ActiveComponents,
        openCandidates: OpenCandidates,
        shared: PlaybackAtomics,
        sync: SyncController,
        demux: DemuxStage,
        video: VideoTrackPlayback?,
        audio: AudioTrackPlayback?,
        subtitles: SubtitlePlayback
    ) {
        self.url = url
        self.isSeekable = isSeekable
        self.audioPassthrough = audioPassthrough
        self.tracks = tracks
        self.opened = opened
        self.openCandidates = openCandidates
        self.shared = shared
        self.sync = sync
        self.demux = demux
        self.video = video
        self.audio = audio
        self.subtitles = subtitles
        let playing = [video?.track, audio?.track].compactMap(\.self)
        duration = playing.compactMap(\.duration).max()
        playingTracks = playing.map(\.index)
        var stages: [any PipelineStage] = [demux]
        if let video { stages.append(video) }
        if let audio { stages.append(audio) }
        stages.append(subtitles)
        self.stages = stages
    }

    /// Implementations chosen for the media, but the display's.
    var components: ActiveComponents {
        var components = opened
        components.videoDecoder = video?.decoderID
        components.audioDecoder = audio?.decoderID
        components.audioOutput = audio?.outputID
        components.subtitleDecoder = subtitles.componentIDs?.decoder
        components.subtitleRenderer = subtitles.componentIDs?.renderer
        return components
    }

    // MARK: Lifecycle

    /// Starts the data-plane threads at `start`, as after an exact seek there; `MediaPipelineBuilder` calls it once. The
    /// clock, and so `position`, holds at the start within the media until playback starts.
    func start(at start: MediaTime) {
        // A seek before the threads run: the Demux thread seeks before its first read, so no frame before it decodes.
        if start > .zero {
            beginSeek(to: start, landing: .exact)
        } else {
            sync.hold(at: 0)
        }
        for stage in stages { stage.start() }
    }

    /// Kernel ids of the running data-plane threads.
    var threadIDs: [UInt64] {
        stages.compactMap(\.threadID)
    }

    /// Stops every data-plane thread and waits for them, so data-plane objects are released here, after their last use.
    nonisolated(nonsending) func shutdown() async {
        requestStop()
        for stage in stages { await stage.join() }
    }

    /// Makes the data-plane threads exit without waiting for them; the owner still calls `shutdown()`.
    func requestStop() {
        shared.stopping.store(true, ordering: .releasing)
        for stage in stages { stage.requestStop() }
    }
}

// MARK: Control

extension MediaPipeline {
    /// Current media time, within the media.
    var position: MediaTime {
        var position = max(sync.position, .zero)
        if let duration { position = min(position, duration) }
        return position
    }

    /// The current seek generation.
    var generation: Generation { shared.currentGeneration }

    /// What display-resample does now, for the statistics.
    var displaySyncStatistics: DisplaySyncStatistics { shared.displaySyncStatistics() }

    /// The clock's current version, to compare with `seekHoldVersion`.
    var clockVersion: ClockVersion { sync.clock.currentVersion }

    /// The video track for the display; `nil` without one.
    var videoStream: VideoStream? {
        guard let video else { return nil }
        return VideoStream(
            shared: shared,
            sync: sync,
            queue: video.queue,
            source: video.source,
            subtitles: subtitles
        )
    }

    /// The video track's format; `nil` without one.
    var videoFormat: VideoFormat? { video?.format }

    /// The data plane's progress in the current generation.
    func progress() -> PlaybackProgress { shared.progress() }

    /// docs/architecture/engine.md#state-machine-and-seeking: starts a new generation at `target` without waiting. The clock holds at
    /// the target, the Demux thread seeks, and each consumer drops older generations. Returns the target within the media.
    @discardableResult
    func seek(to target: MediaTime, mode: SeekMode) -> MediaTime {
        seek(to: target, landing: SeekLanding(mode))
    }

    /// docs/architecture/engine.md#frame-stepping: asks the display's Render thread to show the next queued frame, paused, and hold
    /// the clock there; at most `FrameSteps.maxPending` steps wait. Returns `false`, requesting nothing, without video or
    /// at the last frame: seek with `stepFrame(forward:)` instead.
    func requestFrameStep() -> Bool {
        guard video != nil, !showsLastFrame else { return false }
        shared.frameSteps.request(in: shared.currentGeneration)
        return true
    }

    /// Drops the forward frame steps waiting; `play` lets playback continue from the frame on screen instead. Returns the
    /// steps requested in the current generation, for `frameStepsDone(_:in:)`.
    @discardableResult
    func cancelFrameSteps() -> UInt32 {
        shared.frameSteps.cancel(in: shared.currentGeneration)
    }

    /// Whether the Render thread completed `requested` forward frame steps in `generation`; counts wrap (`FrameSteps`).
    func frameStepsDone(_ requested: UInt32, in generation: Generation) -> Bool {
        Int32(bitPattern: requested &- shared.frameSteps.done(in: generation)) <= 0
    }

    /// Forward frame steps of the current generation wait for the Render thread.
    var hasPendingFrameSteps: Bool {
        shared.frameSteps.pending(in: shared.currentGeneration) > 0
    }

    /// A forward frame step waits for a frame that cannot come while paused: no frame or video packet is queued, and the
    /// Demux thread waits on the audio packet ring, full since audio stopped taking samples.
    var frameStepsStalled: Bool {
        guard let video, let audio, hasPendingFrameSteps, video.queue.isEmpty, video.packets.ring.isEmpty,
              (video.frameGraph?.root.count ?? 0) == 0 else { return false }
        return audio.packets.ring.isFull && !shared.videoEnded.isSet(for: shared.currentGeneration)
    }

    /// docs/architecture/engine.md#frame-stepping: a seek to the frame after (`forward`) or before the one on screen, paused; the
    /// clock holds at that frame. Returns the target, the frame on screen, or `nil` if there is none, forward it is the
    /// last, or the media is unseekable: then forward steps only take queued frames, and a stalled one just pauses.
    func stepFrame(forward: Bool) -> MediaTime? {
        guard isSeekable, let shown = shownFrame else { return nil }
        if forward {
            guard !showsLastFrame else { return nil }
            return seek(to: shown, landing: .frameAfter)
        }
        return seek(to: shown, landing: .frameBefore)
    }

    /// PTS of the frame on screen, or about to be while paused; `nil` without video, or before any frame.
    private var shownFrame: MediaTime? {
        guard video != nil else { return nil }
        let generation = shared.currentGeneration
        let shown = shared.shownFrame.load()
        if shown.generation == generation { return MediaTime(nanoseconds: shown.pts) }
        // Not chosen yet (no vsync, or a throttled one): the display shows the generation's first frame next.
        if shared.videoReady.isSet(for: generation) { return MediaTime(nanoseconds: shared.videoFirstPTS.load(ordering: .relaxed)) }
        // The generation has no frame, so an older one stays on screen.
        if shared.videoEnded.isSet(for: generation), shown.generation != 0 { return MediaTime(nanoseconds: shown.pts) }
        return nil
    }

    /// Every frame of the generation was queued and the display took them all, so the last one is on screen.
    private var showsLastFrame: Bool {
        guard let video else { return false }
        return shared.videoEnded.isSet(for: shared.currentGeneration) && video.queue.isEmpty
    }

    /// Decodes again in a new generation (decoder fallback, reset, format change). A seek still `pending` (before
    /// `playbackRestart`) is issued again with its landing, as its clock may not hold at its frame yet; otherwise an exact
    /// seek to the position. Unseekable media cannot go back: the generation goes on from what the Demux thread reads
    /// next, at its keyframes, and the clock from its first frame.
    func restartDecoding(pending: Bool) {
        let seek = shared.seek
        if !isSeekable {
            self.seek(to: position, landing: .keyframe)
        } else if pending {
            self.seek(to: MediaTime(nanoseconds: seek.target), landing: seek.landing)
        } else {
            self.seek(to: position, mode: .exact)
        }
    }

    @discardableResult
    private func seek(to target: MediaTime, landing: SeekLanding) -> MediaTime {
        let clamped = beginSeek(to: target, landing: landing)
        video?.wake()
        audio?.wake()
        subtitles.wake()
        audio?.flush()
        return clamped
    }

    /// A new generation at `target` within the media, and the Demux thread's seek to it.
    @discardableResult
    private func beginSeek(to target: MediaTime, landing: SeekLanding) -> MediaTime {
        var clamped = max(target, .zero)
        if let duration { clamped = min(clamped, duration) }
        let generation = shared.beginGeneration(seekingTo: clamped.nanoseconds, landing: landing)
        sync.hold(at: clamped.nanoseconds)
        seekHoldVersion = sync.clock.currentVersion
        demux.requestSeek(.init(target: landing.demuxTarget(clamped), mode: landing.demuxMode, generation: generation))
        return clamped
    }

    /// Lets audio start and the clock run once the current generation is ready. The output starts on
    /// `Flow.AudioControl`; the clock waits for its first samples, or runs on host time without audio.
    func play() {
        sync.play()
        audio?.setRunning(true)
    }

    /// Stops audio and the clock at the current media time. Paused, the renderer plays silence and leaves the clock
    /// alone, so the device may stop later on `Flow.AudioControl`.
    func pause() {
        sync.pause()
        audio?.setRunning(false)
    }

    func setRate(_ rate: Double) {
        sync.setRate(rate)
        audio?.setRate(rate)
    }

    /// `volume` is `audio.volume` (0...100).
    func setVolume(_ volume: Double, muted: Bool) {
        let gain = muted ? 0 : min(max(volume / 100, 0), 1)
        shared.volumeBits.store(Float(gain).bitPattern, ordering: .relaxed)
    }

    /// Plays subtitle track `number` (`nil`: none) instead, or `again`, with a decoder and renderer from `factories`
    /// (`SubtitlePlayback.select`); returns the number now playing. Detach the overlays from the display first.
    nonisolated(nonsending) func selectSubtitle(_ number: Int?, factories: SubtitleFactories, again: Bool = false) async -> Int? {
        await subtitles.select(number, factories: factories, again: again, position: { self.position })
    }

    /// `audio.normalize` (docs/architecture/audio.md#loudness-normalization).
    func setNormalizing(_ normalizing: Bool) {
        shared.normalizing.store(normalizing, ordering: .relaxed)
    }
}
