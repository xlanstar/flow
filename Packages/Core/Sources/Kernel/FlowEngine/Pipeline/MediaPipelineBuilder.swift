import FlowComponents
import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os

/// A media source and its demuxer, opened before anything else is built.
struct OpenedMedia {
    let source: any MediaSource
    let demuxer: any Demuxer
    /// `mediaSource` and `demuxer` set.
    let components: ActiveComponents
    let candidates: OpenCandidates
}

/// IDs of the factories that could open a URL, in preference order: while they stay the same, opening it again would
/// choose the same (docs/architecture/modules.md#enabling-and-disabling).
struct OpenCandidates: Sendable, Equatable {
    /// For the URL's scheme, up to the one that opened it: they are tried in order, so later ones cannot change the choice.
    var mediaSources: [String]
    /// All of them: a demuxer ranks by its probe score first, so any may win.
    var demuxers: [String]

    init(_ url: URL, mediaSources: [any MediaSourceFactory], demuxers: [any DemuxerFactory], opened: ActiveComponents) {
        let sources = SchemeMediaOpener.candidates(mediaSources, for: url).map(\.id)
        self.mediaSources = sources.firstIndex { $0 == opened.mediaSource }.map { Array(sources[...$0]) } ?? sources
        self.demuxers = demuxers.map(\.id)
    }
}

/// Builds a `MediaPipeline` off the main actor: opens the media, chooses its tracks, and makes their queues and
/// components (selection and fallback, docs/architecture/engine.md#decoding). Thumbnails open and choose the video track
/// the same way.
// A class: as a struct its value witnesses would cost binary size.
final class MediaPipelineBuilder: Sendable {
    private let request: PipelineRequest
    private let shared: PlaybackAtomics
    private let sync: SyncController
    /// The Demux thread's; a decode thread taking packets wakes it.
    private let demuxWakeup = Wakeup()

    private init(_ request: PipelineRequest) {
        self.request = request
        shared = PlaybackAtomics(statistics: request.statistics)
        sync = SyncController(clock: PlaybackClock(hostClock: request.hostClock), shared: shared)
    }

    private var configuration: EngineConfiguration { request.configuration }

    /// Makes the components and starts the data-plane threads; `shutdown()` the result even if it is never used. Opens
    /// the media first unless `opened` is given, in the same task, so a first load never waits for the main actor in
    /// between (PERF-02); `cancellation` then cancels its source and demuxer. Module calls run `offPool`.
    @concurrent
    static func build(
        _ request: PipelineRequest,
        opened: sending OpenedMedia?,
        cancellation: MediaCancellation
    ) async throws -> sending MediaPipeline {
        let media: OpenedMedia = if let opened {
            opened
        } else {
            try await offPool {
                try openMedia(request.url, mediaSources: request.mediaSources, demuxers: request.demuxers, cancellation: cancellation)
            }
        }
        let builder = MediaPipelineBuilder(request)
        let tracks = media.demuxer.tracks
        // The video decoder (a VideoToolbox session takes about 7 ms) is made while the audio side is (PERF-02).
        async let videoParts = request.acceptedPixelFormats.isEmpty ? nil : builder.makeVideo(tracks)
        let audioTrack = await offPool { builder.makeAudio(tracks) }

        // Why a track plays without a decoder: logged, and reported if neither plays (docs/architecture/engine.md#decoding).
        var dropped: [String] = []
        var audio: AudioTrackPlayback?
        switch audioTrack {
        case .success(let track): audio = track
        case .failure(let error): dropped += error.listedReasons
        case nil: break
        }
        var video: VideoTrackPlayback.Parts?
        switch await videoParts {
        case .success(let parts): video = parts
        case .failure(let error): dropped += error.listedReasons
        case nil: break
        }
        // A track without a decoder is dropped; the other plays alone (docs/codecs.md#playback-rules).
        guard video != nil || audio != nil else { throw EngineError.noPlayableTrack(reasons: dropped) }
        if !dropped.isEmpty {
            let list = dropped.joined(separator: "; ")
            FlowLog.engine.publish(.default, "track dropped: \(list)")
        }
        let pipeline = await builder.assemble(media, video: video, audio: audio)
        // Demux and decode start now, so the first frame is decoding while the control plane sets up the display (PERF-02).
        // Unseekable media starts where the demuxer does (a live stream at its live edge).
        pipeline.start(at: pipeline.isSeekable ? request.start : .zero)
        return pipeline
    }

    /// The subtitle track and the Demux thread for the tracks that play, and the pipeline of them all.
    private func assemble(_ media: OpenedMedia, video: VideoTrackPlayback.Parts?, audio: AudioTrackPlayback?) async -> MediaPipeline {
        let demuxer = media.demuxer
        let tracks = demuxer.tracks
        shared.setTracks(video: video != nil, audio: audio != nil)
        // Subtitles show over video only.
        let subtitleTracks = video == nil ? [] : tracks.filter { if case .subtitle = $0.format { true } else { false } }
        let subtitleSetup = SubtitleSetup(
            attachments: subtitleTracks.isEmpty ? [] : demuxer.attachments,
            shared: shared,
            clock: sync.clock,
            demuxWakeup: demuxWakeup,
            configuration: configuration,
            step: video?.paths.format.frameRate?.frameDuration ?? MediaTime(value: 1, timescale: 60),
            onEvent: request.onEvent
        )
        let number = switch request.subtitleTrack {
        case .defaultTrack: SubtitleSetup.defaultNumber(in: subtitleTracks, languages: configuration.subtitleLanguages)
        case .number(let number): number
        }
        let adjustment = request.subtitleAdjustment
        let factories = request.subtitles
        var subtitle: (number: Int, made: SubtitleSetup.Made)?
        if let number, let made = await offPool({ subtitleSetup.make(number, tracks: subtitleTracks, adjustment: adjustment, factories: factories) }) {
            subtitle = (number, made)
        }
        let playing = [video?.track, audio?.track].compactMap(\.self)
        demuxer.setEnabledTracks(Set(playing.map(\.index) + [subtitle?.made.worker.packets.trackIndex].compactMap(\.self)))
        let onEvent = request.onEvent
        let demux = DemuxStage(DemuxWorker(
            source: PacketSource(media),
            wakeup: demuxWakeup,
            shared: shared,
            queues: [video?.paths.packets, audio?.packets].compactMap(\.self),
            subtitles: [subtitle?.made.worker.packets],
            readahead: configuration.packetReadahead,
            onError: { onEvent(.demux(String(describing: $0), failureReason: PlayerError.failureReason(of: $0))) }
        ))
        return MediaPipeline(
            url: request.url,
            isSeekable: demuxer.isSeekable,
            audioPassthrough: request.audioPassthrough,
            tracks: tracks,
            opened: media.components,
            openCandidates: media.candidates,
            shared: shared,
            sync: sync,
            demux: demux,
            video: video.map { VideoTrackPlayback($0, shared: shared) },
            audio: audio,
            subtitles: SubtitlePlayback(
                tracks: subtitleTracks,
                setup: subtitleSetup,
                adjustment: request.subtitleAdjustment,
                playing: subtitle,
                demux: demux
            )
        )
    }

    // MARK: Tracks

    /// `nil` without an audio track; fails without a decoder or an output for it. Passes it through if
    /// `audio.passthrough` allows (docs/architecture/audio.md#passthrough).
    private func makeAudio(_ tracks: [Track]) -> Result<AudioTrackPlayback, EngineError>? {
        guard let (track, format) = Self.audioTrack(in: tracks) else { return nil }
        let onEvent = request.onEvent
        // Set before `make`: the output may report a change as soon as it exists.
        let source = AudioSourceProxy { onEvent(.audioOutputFormat) }
        let packets = packetQueue(track)
        do throws(EngineError) {
            let chain = try AudioChain.make(
                format,
                passthrough: request.audioPassthrough,
                outputs: request.audioOutputs,
                decoders: ComponentSelector(.audioDecoder),
                factories: request.audioDecoders,
                source: source,
                loudness: LoudnessHistory(),
                shared: shared,
                configuration: configuration,
                producerWakeup: packets.consumerWakeup
            )
            let worker = AudioDecodeWorker(
                decoder: chain.decoder,
                packets: packets,
                sink: chain.sink,
                shared: shared,
                highWaterFrames: chain.highWaterFrames,
                onFailure: { onEvent(.audioDecode(String(describing: $0))) }
            )
            source.install(AudioRenderer(pcm: chain.pcm, shared: shared, sync: sync), channelCount: chain.output.format.channelCount, .beforeFirstStart)
            return .success(AudioTrackPlayback(
                track: track,
                format: format,
                worker: worker,
                chain: chain,
                source: source,
                shared: shared,
                sync: sync,
                configuration: configuration
            ))
        } catch {
            return .failure(error)
        }
    }

    // Default track first, then the first of its kind (docs/codecs.md#playback-rules).
    static func videoTrack(in tracks: [Track]) -> (Track, VideoFormat)? {
        let candidates = tracks.compactMap { track -> (Track, VideoFormat)? in
            if case .video(let format) = track.format { return (track, format) }
            return nil
        }
        return candidates.first { $0.0.isDefault } ?? candidates.first
    }

    static func audioTrack(in tracks: [Track]) -> (Track, AudioFormat)? {
        let candidates = tracks.compactMap { track -> (Track, AudioFormat)? in
            if case .audio(let format) = track.format { return (track, format) }
            return nil
        }
        return candidates.first { $0.0.isDefault } ?? candidates.first
    }

    // MARK: Queues

    /// A track's packet ring; its decode thread's wakeup is `consumerWakeup`.
    private func packetQueue(_ track: Track) -> PacketQueue {
        PacketQueue(
            trackIndex: track.index,
            capacity: configuration.packetCapacity,
            lowWater: configuration.packetLowWater,
            consumerWakeup: Wakeup(),
            producerWakeup: demuxWakeup
        )
    }

    /// The PCM ring for `format` and its high water in frames (`EngineConfiguration.audioHighWater`); also for an output
    /// format change.
    static func pcmBuffer(
        _ format: PCMFormat,
        configuration: EngineConfiguration,
        producerWakeup: Wakeup
    ) -> (pcm: PCMBuffer, highWaterFrames: Int) {
        let rate = Double(format.sampleRate)
        let lowWaterFrames = Int(rate * configuration.audioLowWater)
        // Truncation can merge waters less than one frame apart.
        let highWaterFrames = max(Int(rate * configuration.audioHighWater), lowWaterFrames + 1)
        let pcm = PCMBuffer(
            format: format,
            capacityFrames: Int(rate * (configuration.audioHighWater + configuration.audioHeadroom)),
            lowWaterFrames: lowWaterFrames,
            producerWakeup: producerWakeup
        )
        return (pcm, highWaterFrames)
    }

    // MARK: Open

    /// Opens the media source and the demuxer off the main actor, so `load` can keep the current media if they fail
    /// (docs/architecture/player-api.md#commands-and-properties).
    @concurrent
    static func open(
        _ url: URL,
        mediaSources: [any MediaSourceFactory],
        demuxers: [any DemuxerFactory],
        cancellation: MediaCancellation
    ) async throws -> sending OpenedMedia {
        try await offPool { try openMedia(url, mediaSources: mediaSources, demuxers: demuxers, cancellation: cancellation) }
    }

    /// `cancellation` cancels the source as soon as it is open, so a connect stalled on the network or a demuxer stalled
    /// on reading its header returns, and the demuxer once made.
    static func openMedia(
        _ url: URL,
        mediaSources: [any MediaSourceFactory],
        demuxers factories: [any DemuxerFactory],
        cancellation: MediaCancellation
    ) throws -> OpenedMedia {
        var components = ActiveComponents()
        let opener = SchemeMediaOpener(factories: mediaSources)
        let source: any MediaSource
        (source, components.mediaSource) = try opener.openSource(url, cancellation: cancellation)
        // An HLS demuxer opens playlists and segments while it is made.
        cancellation.add(opener)

        let demuxers = ComponentSelector.demuxers(factories, for: source)
        guard !demuxers.factories.isEmpty else { throw EngineError.unsupportedContainer }
        var selector = ComponentSelector(.demuxer)
        var failureReason: String?
        let demuxer: any Demuxer
        do {
            demuxer = try selector.select(demuxers, id: \.id) { factory in
                do {
                    return try factory.make(source, opener: opener)
                } catch {
                    failureReason = failureReason ?? PlayerError.failureReason(of: error)
                    throw error
                }
            }
        } catch {
            // A demuxer that failed on a source's error (a network failure, also of a URL it opened) could not read the
            // media, whatever its format (docs/architecture/player-api.md#errors).
            guard case .allCandidatesFailed(_, let reasons) = error, let failureReason else { throw error }
            throw EngineError.cannotOpen(url, reasons: reasons, failureReason: failureReason)
        }
        cancellation.add(demuxer)
        components.demuxer = selector.chosen
        return OpenedMedia(
            source: source,
            demuxer: demuxer,
            components: components,
            candidates: OpenCandidates(url, mediaSources: mediaSources, demuxers: factories, opened: components)
        )
    }
}

// MARK: Video

extension MediaPipelineBuilder {
    /// `nil` without a video track. With `render.frame-nodes` that compile to segments, the decoder writes into a
    /// Frame Graph whose chain is built here; otherwise straight into the `FrameQueue`, as without one.
    private func makeVideo(_ tracks: [Track]) async -> Result<VideoTrackPlayback.Parts, EngineError>? {
        guard let (track, format) = Self.videoTrack(in: tracks) else { return nil }
        let packets = packetQueue(track)
        let setup = FrameGraphSetup(
            entries: request.frameNodes,
            types: request.nodeTypes,
            runtimes: request.frameRuntimes,
            display: request.acceptedPixelFormats,
            highWater: configuration.videoFrameHighWater,
            displayFramesInFlight: request.displayFramesInFlight,
            preread: FramePreread(configuration)
        )
        let plan = await offPool { setup.compile(excluded: [:]) }
        let paths = VideoPathFactory(
            format: format,
            packets: packets,
            // For the decoder and a Frame Graph's read-ahead: either may write it, from load or later.
            queue: FrameQueue(
                capacity: VideoFrameBudget.frameQueueCapacity(highWater: setup.highWater, displayFramesInFlight: setup.displayFramesInFlight),
                lowWater: configuration.videoFrameLowWater,
                producerWakeup: packets.consumerWakeup
            ),
            shared: shared,
            sync: sync,
            configuration: configuration,
            onEvent: request.onEvent
        )
        do {
            let path = try await paths.make(setup, plan: plan, factories: request.videoDecoders, decoders: ComponentSelector(.videoDecoder))
            return .success(VideoTrackPlayback.Parts(path: path, paths: paths, track: track, setup: setup, plan: plan))
        } catch {
            return .failure(error)
        }
    }
}
