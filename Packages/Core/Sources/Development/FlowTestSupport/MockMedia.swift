public import FlowMedia
public import FlowModuleAPI
public import Foundation
public import Synchronization

// Mock modules for core and integration tests (docs/architecture.md#testing): no GPU, no vendored libraries.

public struct MockError: LocalizedError, CustomStringConvertible {
    public var description: String
    /// As a network error's system description in the app's language; `nil` for an English-only error.
    public var errorDescription: String?

    public init(description: String, errorDescription: String? = nil) {
        self.description = description
        self.errorDescription = errorDescription
    }
}

/// Synthetic clip: 30 fps video (keyframe every 10 frames), 48 kHz stereo audio in 1024-frame packets, and subtitle
/// tracks (indices 2...) of one packet per cue.
public struct MockMedia: Sendable {
    public var duration: Double
    public var hasVideo: Bool
    public var hasAudio: Bool
    public var subtitles: [MockSubtitleTrack]
    /// Video length when it differs from `duration` (audio length).
    public var videoDuration: Double?
    /// `readPacket` throws instead of returning a packet at or after this time (seconds).
    public var readFailsAt: Double?
    /// The `errorDescription` of that error.
    public var readFailureReason: String?
    /// The video track's color, e.g. PQ for HDR.
    public var videoColor: ColorInfo
    /// `Demuxer.isSeekable`; `false`, like a live stream, `seek` throws.
    public var isSeekable: Bool

    public static let frameRate: Int64 = 30
    public static let sampleRate = 48_000
    public static let audioPacketFrames: Int64 = 1024
    public static let keyframeInterval: Int64 = 10

    public init(
        duration: Double = 1.0,
        hasVideo: Bool = true,
        hasAudio: Bool = true,
        videoDuration: Double? = nil,
        readFailsAt: Double? = nil,
        readFailureReason: String? = nil,
        subtitles: [MockSubtitleTrack] = [],
        videoColor: ColorInfo = .bt709,
        isSeekable: Bool = true
    ) {
        self.duration = duration
        self.hasVideo = hasVideo
        self.hasAudio = hasAudio
        self.subtitles = subtitles
        self.videoDuration = videoDuration
        self.readFailsAt = readFailsAt
        self.readFailureReason = readFailureReason
        self.videoColor = videoColor
        self.isSeekable = isSeekable
    }

    public var videoFrameCount: Int64 { Int64((videoDuration ?? duration) * Double(Self.frameRate)) }
    public var audioPacketCount: Int64 {
        (Int64(duration * Double(Self.sampleRate)) + Self.audioPacketFrames - 1) / Self.audioPacketFrames
    }
}

/// A `.movText` subtitle track of `MockMedia`; `MockSubtitleDecoder` turns each cue into one ASS event.
public struct MockSubtitleTrack: Sendable {
    public struct Cue: Sendable {
        /// Seconds.
        public var start: Double
        public var duration: Double
        public var text: String

        public init(start: Double, duration: Double, text: String) {
            self.start = start
            self.duration = duration
            self.text = text
        }
    }

    public var isDefault: Bool
    public var language: String?
    public var title: String?
    /// In start order.
    public var cues: [Cue]

    public init(isDefault: Bool = true, language: String? = nil, title: String? = nil, cues: [Cue]) {
        self.isDefault = isDefault
        self.language = language
        self.title = title
        self.cues = cues
    }
}

/// Cue texts as UTF-8 packet bytes.
// @unchecked: the bytes are written once at creation and only read afterwards.
final class MockCueBytes: @unchecked Sendable {
    let texts: [UnsafeMutableRawBufferPointer]

    init(_ tracks: [MockSubtitleTrack]) {
        texts = tracks.flatMap(\.cues).map { cue in
            let utf8 = Array(cue.text.utf8)
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(utf8.count, 1), alignment: 1)
            buffer.copyBytes(from: utf8)
            return UnsafeMutableRawBufferPointer(rebasing: buffer[0..<utf8.count])
        }
    }

    deinit {
        for text in texts { text.deallocate() }
    }
}

// @unchecked: the bytes are written once at creation and only read afterwards.
final class MockPacketBytes: @unchecked Sendable {
    static let shared = MockPacketBytes()
    let pointer: UnsafeMutableRawBufferPointer = {
        let pointer = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 8)
        pointer.initializeMemory(as: UInt8.self, repeating: 0)
        return pointer
    }()
}

public struct MockSource: MediaSource {
    public let url: URL
    /// What `connect()` throws, if anything.
    public var connectError: MockError?
    public var isSeekable: Bool { true }
    public var length: Int64? { nil }

    public init(url: URL, connectError: MockError? = nil) {
        self.url = url
        self.connectError = connectError
    }

    public func connect() throws {
        if let connectError { throw connectError }
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { 0 }
}

/// Opens `mock:` URLs as empty `MockSource`s.
public struct MockSourceFactory: MediaSourceFactory {
    public var id: String
    public var schemes: Set<String> { ["mock"] }
    public var failsToOpen: Bool
    /// What the sources' `connect()` throws, as a server that cannot be reached.
    public var connectError: MockError?

    public init(id: String = "mock-source", failsToOpen: Bool = false, connectError: MockError? = nil) {
        self.id = id
        self.failsToOpen = failsToOpen
        self.connectError = connectError
    }

    public func open(_ url: URL) throws -> any MediaSource {
        if failsToOpen { throw MockError(description: "\(id) cannot open") }
        return MockSource(url: url, connectError: connectError)
    }
}

public struct MockDemuxerFactory: DemuxerFactory {
    public var id: String
    public var media: MockMedia
    /// `make` waits for it.
    public var makeGate: MockGate?
    /// Its demuxers' `seek` waits for it, so a new generation reads no packet until it opens.
    public var seekGate: MockGate?
    /// What its demuxers were asked to seek to.
    public let seeks = Seeks()

    public final class Seeks: Sendable {
        /// `Demuxer.seek` targets, in order.
        public let targets = Mutex<[MediaTime]>([])
    }

    public init(id: String = "mock-demuxer", media: MockMedia, makeGate: MockGate? = nil, seekGate: MockGate? = nil) {
        self.id = id
        self.media = media
        self.makeGate = makeGate
        self.seekGate = seekGate
    }

    public func probe(_ source: any MediaSource) -> ProbeScore { .certain }

    public func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        makeGate?.pass()
        return MockDemuxer(media: media, seeks: seeks, seekGate: seekGate)
    }
}

/// Interleaves `MockMedia` packets in PTS order; seeks to the keyframe at or before the target.
public final class MockDemuxer: Demuxer {
    public let media: MockMedia
    public let tracks: [Track]
    private var enabled: Set<Int> = []
    private var nextVideo: Int64 = 0
    private var nextAudio: Int64 = 0
    /// Next cue per subtitle track.
    private var nextCue: [Int]
    private let cueBytes: MockCueBytes
    /// Every `setEnabledTracks`, in order.
    public private(set) var enabledHistory: [Set<Int>] = []
    private let seeks: MockDemuxerFactory.Seeks?
    private let seekGate: MockGate?

    public init(media: MockMedia, seeks: MockDemuxerFactory.Seeks? = nil, seekGate: MockGate? = nil) {
        self.media = media
        self.seeks = seeks
        self.seekGate = seekGate
        var tracks: [Track] = []
        if media.hasVideo {
            tracks.append(Track(
                index: 0,
                format: .video(VideoFormat(
                    codec: .h264,
                    chromaFormat: .yuv420,
                    chromaBitDepth: 8,
                    size: PixelSize(width: 64, height: 36),
                    color: media.videoColor,
                    frameRate: FrameRate(Int32(MockMedia.frameRate))
                )),
                duration: MediaTime(value: media.videoFrameCount, timescale: Int32(MockMedia.frameRate)),
                isDefault: true
            ))
        }
        if media.hasAudio {
            tracks.append(Track(
                index: 1,
                format: .audio(AudioFormat(codec: .aac, sampleRate: MockMedia.sampleRate, channelLayout: .stereo)),
                duration: MediaTime(seconds: media.duration, timescale: Int32(MockMedia.sampleRate))
            ))
        }
        for (offset, track) in media.subtitles.enumerated() {
            tracks.append(Track(
                index: 2 + offset,
                format: .subtitle(SubtitleFormat(codec: .movText)),
                isDefault: track.isDefault,
                language: track.language,
                title: track.title
            ))
        }
        self.tracks = tracks
        nextCue = Array(repeating: 0, count: media.subtitles.count)
        cueBytes = MockCueBytes(media.subtitles)
    }

    public func setEnabledTracks(_ indices: Set<Int>) {
        enabled = indices
        enabledHistory.append(indices)
    }

    /// The track of the next cue of an enabled subtitle track due no later than `time`, or the earliest one if none is.
    private func nextSubtitle(before time: MediaTime?) -> Int? {
        var best: (track: Int, start: MediaTime)?
        for (track, subtitles) in media.subtitles.enumerated() where enabled.contains(2 + track) {
            guard nextCue[track] < subtitles.cues.count else { continue }
            let start = MediaTime(seconds: subtitles.cues[nextCue[track]].start)
            if best.map({ start < $0.start }) ?? true { best = (track, start) }
        }
        guard let best, time.map({ best.start <= $0 }) ?? true else { return nil }
        return best.track
    }

    private func subtitlePacket(track: Int) -> Packet {
        let cue = nextCue[track]
        nextCue[track] += 1
        let value = media.subtitles[track].cues[cue]
        let offset = media.subtitles[..<track].reduce(0) { $0 + $1.cues.count }
        return Packet(
            trackIndex: 2 + track,
            pts: MediaTime(seconds: value.start),
            dts: MediaTime(seconds: value.start),
            duration: MediaTime(seconds: value.duration),
            isKeyframe: true,
            bytes: UnsafeRawBufferPointer(cueBytes.texts[offset + cue]),
            owner: cueBytes
        )
    }

    public func readPacket() throws -> Packet? {
        let videoTime = enabled.contains(0) && nextVideo < media.videoFrameCount
            ? MediaTime(value: nextVideo, timescale: Int32(MockMedia.frameRate)) : nil
        let audioTime = enabled.contains(1) && nextAudio < media.audioPacketCount
            ? MediaTime(value: nextAudio * MockMedia.audioPacketFrames, timescale: Int32(MockMedia.sampleRate)) : nil
        if let failsAt = media.readFailsAt, let next = [videoTime, audioTime].compactMap(\.self).min(), next.seconds >= failsAt {
            throw MockError(description: "read failed", errorDescription: media.readFailureReason)
        }
        let bytes = UnsafeRawBufferPointer(MockPacketBytes.shared.pointer)
        let first = [videoTime, audioTime].compactMap(\.self).min()
        if let track = nextSubtitle(before: first) {
            return subtitlePacket(track: track)
        }
        if let videoTime, audioTime.map({ videoTime <= $0 }) ?? true {
            defer { nextVideo += 1 }
            return Packet(
                trackIndex: 0, pts: videoTime, dts: videoTime, duration: MediaTime(value: 1, timescale: 30),
                isKeyframe: nextVideo % MockMedia.keyframeInterval == 0, bytes: bytes, owner: MockPacketBytes.shared
            )
        }
        if let audioTime {
            defer { nextAudio += 1 }
            return Packet(
                trackIndex: 1, pts: audioTime, dts: audioTime,
                duration: MediaTime(value: MockMedia.audioPacketFrames, timescale: Int32(MockMedia.sampleRate)),
                isKeyframe: true, bytes: bytes, owner: MockPacketBytes.shared
            )
        }
        return nil
    }

    public var isSeekable: Bool { media.isSeekable }

    public func seek(to time: MediaTime, mode: SeekMode) throws {
        guard media.isSeekable else { throw MockError(description: "mock media is not seekable") }
        seekGate?.pass()
        seeks?.targets.withLock { $0.append(time) }
        let frame = min(time.converted(to: Int32(MockMedia.frameRate), rounding: .down).value, media.videoFrameCount)
        nextVideo = frame / MockMedia.keyframeInterval * MockMedia.keyframeInterval
        let keyframeTime = MediaTime(value: nextVideo, timescale: Int32(MockMedia.frameRate))
        let landed = media.hasVideo ? keyframeTime : time
        let samples = landed.converted(to: Int32(MockMedia.sampleRate), rounding: .down).value
        nextAudio = samples / MockMedia.audioPacketFrames
        // Like mov: each subtitle track restarts at the cue at or before where the seek landed.
        for (track, subtitles) in media.subtitles.enumerated() {
            let after = subtitles.cues.firstIndex { MediaTime(seconds: $0.start) > landed } ?? subtitles.cues.count
            nextCue[track] = max(after - 1, 0)
        }
    }
}

/// A source whose reads, or its connect, block like a stalled network share until `cancel()`; then they throw.
public final class StallingSource: MediaSource {
    /// Where the source blocks.
    public enum Stall: Sendable {
        /// `connect()`, as a server that never answers.
        case connect
        /// Every read, as a share that stops answering once open.
        case read
    }

    public let url: URL
    public let stall: Stall
    public var isSeekable: Bool { true }
    public var length: Int64? { nil }
    /// A connect or read is blocked.
    public let isBlocked = Atomic<Bool>(false)
    private let cancelled = Atomic<Bool>(false)

    public var isCancelled: Bool { cancelled.load(ordering: .acquiring) }

    public init(url: URL = URL(filePath: "/stalling.mock"), stall: Stall = .read) {
        self.url = url
        self.stall = stall
    }

    public func connect() throws {
        if stall == .connect { try block() }
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        try block()
    }

    private func block() throws -> Never {
        while !cancelled.load(ordering: .acquiring) {
            isBlocked.store(true, ordering: .releasing)
            Thread.sleep(forTimeInterval: 0.001)
        }
        throw MockError(description: "cancelled")
    }

    public func cancel() {
        cancelled.store(true, ordering: .releasing)
    }
}

/// Opens every URL as one `StallingSource`.
public struct StallingSourceFactory: MediaSourceFactory {
    public let source: StallingSource
    public var id: String { "stalling-source" }
    public var schemes: Set<String> { ["file", "mock"] }

    public init(source: StallingSource = StallingSource()) {
        self.source = source
    }

    public func open(_ url: URL) throws -> any MediaSource { source }
}

/// Reads its source's header in `make`, which a `StallingSource` blocks.
public struct ReadingDemuxerFactory: DemuxerFactory {
    public var id: String { "reading-demuxer" }
    public var media: MockMedia

    public init(media: MockMedia = MockMedia()) {
        self.media = media
    }

    public func probe(_ source: any MediaSource) -> ProbeScore { .certain }

    public func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        var header: UInt64 = 0
        _ = try withUnsafeMutableBytes(of: &header) { try source.read(into: $0, at: 0) }
        return MockDemuxer(media: media)
    }
}
