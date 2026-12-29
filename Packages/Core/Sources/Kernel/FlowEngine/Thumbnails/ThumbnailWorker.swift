import FlowComponents
import FlowGraph
import FlowMedia
import FlowModuleAPI
import Foundation

/// The thumbnail pipeline's components (docs/architecture/engine.md#thumbnails): a media source, demuxer, background decoder,
/// and image renderer of its own, opened on the first job and never shared with playback.
// @unchecked Sendable: made on the main actor, then used only on `Flow.Thumbnail`, one job at a time; `cancel()` is
// thread-safe.
final class ThumbnailWorker: @unchecked Sendable {
    /// `ComponentStore` snapshot and the media to open.
    struct Source: Sendable {
        var url: URL
        var mediaSources: [any MediaSourceFactory]
        var demuxers: [any DemuxerFactory]
        var videoDecoders: [any VideoDecoderFactory]
        var imageRuntimes: [any ImageRuntime]
    }

    struct Job: Sendable {
        var time: MediaTime
        var size: PixelSize
        var rotation: Rotation
        /// Keyframes already cached: found again, they are not decoded.
        var cached: [MediaTime]
    }

    enum Output: Sendable {
        case rendered(RenderedImage, keyframe: MediaTime)
        case cached(keyframe: MediaTime)
    }

    /// Packets read after a seek before giving up on finding a keyframe of the track.
    static let packetLimit = 256

    private let source: Source
    private let cancellation = MediaCancellation()
    private var opened: Opened?
    private var generation: UInt32 = 0

    /// A class: a struct of existentials would add value witnesses to the binary.
    private final class Opened {
        let demuxer: any Demuxer
        let track: Int
        let format: VideoFormat
        let decoder: any VideoDecoder
        let sink: ThumbnailSink
        let renderer: any ImageRenderer

        init(demuxer: any Demuxer, track: Int, format: VideoFormat, decoder: any VideoDecoder, sink: ThumbnailSink, renderer: any ImageRenderer) {
            self.demuxer = demuxer
            self.track = track
            self.format = format
            self.decoder = decoder
            self.sink = sink
            self.renderer = renderer
        }
    }

    init(_ source: Source) {
        self.source = source
    }

    /// `Flow.Thumbnail`. The keyframe at or before `job.time`, drawn at `job.size`; `nil` if the track has none there.
    func run(_ job: Job) throws -> Output? {
        let opened = try opened ?? open()
        self.opened = opened
        guard let packet = try keyframe(at: job.time, in: opened), let pts = packet.pts ?? packet.dts else { return nil }
        if job.cached.contains(pts) { return .cached(keyframe: pts) }
        guard let frame = try decode(packet, with: opened) else { return nil }
        let plan = try DisplayGraph.compile(DisplayGraphInput(
            source: StreamSpec(video: opened.format, pixelFormat: opened.decoder.outputFormat),
            // A preview's 8 bits suffice, and noise would only blur it.
            options: RenderOptions(rotation: job.rotation, dither: .no),
            outputSize: job.size,
            capability: .sdr
        )).plan
        return try .rendered(opened.renderer.render(frame, plan: plan), keyframe: frame.pts)
    }

    /// `Flow.Thumbnail`. Releases every component; the next job opens them again.
    func close() {
        opened = nil
    }

    /// Any thread: a job reading the media returns soon and throws, and so does every later one. For a worker about to
    /// be released.
    func cancel() {
        cancellation.cancel()
    }

    private func open() throws -> Opened {
        let media = try MediaPipelineBuilder.openMedia(
            source.url, mediaSources: source.mediaSources, demuxers: source.demuxers, cancellation: cancellation
        )
        guard let (track, format) = MediaPipelineBuilder.videoTrack(in: media.demuxer.tracks) else {
            throw EngineError.noPlayableTrack(reasons: ["no video track"])
        }
        media.demuxer.setEnabledTracks([track.index])
        // The selector's non-generic `select`: the generic one would be specialized again for these types (binary size).
        // The renderer first: the decoder outputs a layout its runtime samples (docs/architecture/engine.md#decoding).
        let runtimes = source.imageRuntimes
        var rendererChoice = ComponentSelector(.imageRenderer)
        var renderer: (any ImageRenderer)?
        var accepted: Set<VideoPixelFormat> = []
        try rendererChoice.select(ids: runtimes.map(\.id.rawValue), declined: [], make: {
            renderer = try runtimes[$0].makeImageRenderer()
            accepted = runtimes[$0].acceptedPixelFormats
        })
        let sink = ThumbnailSink()
        let decoders = ComponentSelector.videoDecoders(source.videoDecoders, for: format, accepting: accepted)
        var decoderChoice = ComponentSelector(.videoDecoder)
        var decoder: (any VideoDecoder)?
        try decoderChoice.select(ids: decoders.factories.map(\.id), declined: decoders.declined, make: {
            let made = try decoders.factories[$0].makeBackground(format, accepting: accepted, heldFrames: ThumbnailSink.capacity, sink: sink)
            guard accepted.contains(made.outputFormat) else { throw OutputFormatNotAccepted(format: made.outputFormat) }
            decoder = made
        })
        // Both set by the `make` that succeeded.
        return Opened(
            demuxer: media.demuxer,
            track: track.index,
            format: format,
            decoder: decoder.unsafelyUnwrapped,
            sink: sink,
            renderer: renderer.unsafelyUnwrapped
        )
    }

    /// Only the keyframe is read: later packets of the GOP are never decoded.
    private func keyframe(at time: MediaTime, in opened: Opened) throws -> Packet? {
        try opened.demuxer.seek(to: time, mode: .keyframe)
        for _ in 0..<Self.packetLimit {
            guard let packet = try opened.demuxer.readPacket() else { return nil }
            if packet.trackIndex == opened.track, packet.isKeyframe { return packet }
        }
        return nil
    }

    /// Decodes `packet` alone and drains it; the decoder is flushed for the next keyframe.
    private func decode(_ packet: Packet, with opened: Opened) throws -> VideoFrame? {
        generation &+= 1
        // A keyframe before an edit list's start is still the picture to show.
        let shown = Packet(
            trackIndex: packet.trackIndex,
            pts: packet.pts,
            dts: packet.dts,
            duration: packet.duration,
            isKeyframe: true,
            bytes: packet.bytes,
            owner: packet.owner,
            padding: packet.padding,
            generation: generation
        )
        defer { opened.decoder.flush() }
        try opened.decoder.decode(shown)
        try opened.decoder.drain()
        var frame: VideoFrame?
        while let next = opened.sink.frames.pop() {
            if frame == nil, next.generation == generation { frame = next }
        }
        return frame
    }
}

/// Frames of the thumbnail decoder: pushed by its callback or `drain`, popped on `Flow.Thumbnail` after `drain`.
final class ThumbnailSink: FrameSink {
    /// The decoder's `heldFrames`: nothing else keeps a frame once the thumbnail is drawn.
    static let capacity = 4
    let frames = SPSCRing<VideoFrame>(capacity: capacity)

    func push(_ frame: VideoFrame) {
        // Full only if a decoder emits more than one frame per keyframe; the extras are not needed.
        _ = frames.push(frame)
    }

    func framesInFlightDidDecrease() {}
}
