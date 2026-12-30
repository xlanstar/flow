import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// Clips from `scripts/make-fixtures.sh`.
enum Fixture: String, CaseIterable, CustomTestStringConvertible {
    case h264AAC = "h264-aac.mp4"
    case hevc10AAC = "hevc10-aac.mov"
    case hevc10HDR10 = "hevc10-hdr10.mp4"
    case h264Rotate90 = "h264-rotate90.mp4"
    case h264VideoOnly = "h264-video-only.mp4"
    case alacAudioOnly = "alac-audio-only.m4a"
    case h264SAR = "h264-sar.mp4"
    case h264Gray = "h264-gray.mp4"
    case h264MovText = "h264-movtext.mp4"
    case h264MovTextTitled = "h264-movtext-titled.mp4"
    case h264Chapters = "h264-chapters.mp4"
    case proRes422HQ = "prores-422hq.mov"
    case proRes4444 = "prores-4444.mov"
    case vp9AAC = "vp9-aac.mp4"
    case vp9TenBitPQ = "vp9-10bit-pq.mp4"
    case h264AACMKV = "h264-aac.mkv"
    case hevc10AACMKV = "hevc10-aac.mkv"
    case h264Rotate90MKV = "h264-rotate90.mkv"
    case vp9OpusWebM = "vp9-opus.webm"
    case vp9TenBitHDR10WebM = "vp9-10bit-hdr10.webm"
    case h264SubtitlesMKV = "h264-subtitles.mkv"
    case vorbisAudioOnly = "vorbis-audio-only.ogg"
    case flacAudioOnly = "flac-audio-only.flac"
    case mp3AudioOnly = "mp3-audio-only.mp3"
    case aacAudioOnly = "aac-audio-only.aac"
    case aacHEVBR = "aac-he-vbr.aac"
    case pcmAudioOnly = "pcm-audio-only.wav"
    case ac3Surround = "ac3-51.mp4"
    case ac3SurroundTS = "ac3-51.ts"
    case eac3SurroundMKV = "eac3-51.mkv"
    case dtsSurroundMKV = "dts-51.mkv"
    case trueHDSurroundMKV = "truehd-51.mkv"
    case pcmBlurayM2TS = "pcm-bluray-51.m2ts"
    case hevcGray = "hevc-gray.mp4"
    case hevcYUV422 = "hevc-yuv422.mp4"
    case hevc10YUV422 = "hevc10-yuv422.mp4"
    case hevcYUV444 = "hevc-yuv444.mp4"
    case hevc10YUV444 = "hevc10-yuv444.mp4"
    case hevc12YUV422 = "hevc12-yuv422.mp4"
    case hevc10Gray = "hevc10-gray.mp4"
    case hevcBPyramid = "hevc-bpyramid-pts-dts.mp4"
    case h264TenBitYUV422 = "h264-10bit-yuv422.mp4"
    case vp9YUV444WebM = "vp9-yuv444.webm"
    case h264GBR = "h264-gbr.mp4"
    case hevcGBR = "hevc-gbr.mp4"
    case hevc10GBR = "hevc10-gbr.mp4"
    case vp9GBRWebM = "vp9-gbr.webm"
    case vp9TenBitGBRWebM = "vp9-10bit-gbr.webm"
    case vp8WebM = "vp8.webm"
    case mpeg2MKV = "mpeg2.mkv"
    case mpeg4MP4 = "mpeg4.mp4"
    case h264TFF1080i = "h264-1080i-tff.mp4"
    case h264BFF480i = "h264-480i-bff.mp4"
    case h264Telecine480i = "h264-480i-telecine.mp4"
    case h264TFF1080iTS = "h264-1080i-tff.ts"
    case mpeg2TFF480i = "mpeg2-480i-tff.mkv"
    case h264SoftTelecine480iTS = "h264-480i-soft-telecine.ts"
    case h264SoftTelecine480i = "h264-480i-soft-telecine.mp4"
    case h264SoftTelecine480iBFrames = "h264-480i-soft-telecine-bframes.mp4"
    case h264AACTS = "h264-aac.ts"
    case hevc10HDR10M2TS = "hevc10-hdr10.m2ts"
    case h264AACM2TS = "h264-aac.m2ts"
    case h264AACLATMTS = "h264-aac-latm.ts"
    case h264PrivateDataM2TS = "h264-private-data.m2ts"
    case mpeg2TS = "mpeg2.ts"
    case h264AACDiscontinuityTS = "h264-aac-discontinuity.ts"
    case h264MP3AVI = "h264-mp3.avi"
    case h264AACFLV = "h264-aac.flv"
    case av1AAC = "av1-aac.mp4"
    case av1TenBitHDR10MKV = "av1-10bit-hdr10.mkv"
    case av1GrainWebM = "av1-grain.webm"
    case av1YUV444MKV = "av1-yuv444.mkv"

    var testDescription: String { rawValue }

    func data() throws -> Data {
        try Fixtures.data(rawValue)
    }

    func source() throws -> MemorySource {
        try MemorySource(data: data(), name: rawValue)
    }
}

/// The fixture lacks the track a test expects.
struct UnexpectedTrack: Error {}

/// Collects decoded PCM.
final class CollectingSink: PCMSink {
    let channelCount: Int
    private(set) var samples: [Float] = []
    private(set) var timestamps: [(frame: Int, pts: MediaTime)] = []

    init(channelCount: Int) {
        self.channelCount = channelCount
    }

    var frameCount: Int { samples.count / channelCount }

    func reset() {
        samples.removeAll()
        timestamps.removeAll()
    }

    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        #expect(samples.count % channelCount == 0, "Writes must be whole interleaved frames")
        if let pts { timestamps.append((frameCount, pts)) }
        self.samples.append(contentsOf: samples)
    }
}

/// Observes when an object is released.
final class Weak {
    weak var object: AnyObject?

    init(_ object: AnyObject) {
        self.object = object
    }
}

/// `Packet.owner` of bytes copied out of another packet, standing in for another demuxer's.
final class PacketBytes: Sendable {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }
}

/// Reads `base` until `stall()`; then a read blocks, like one stalled on the network, until `cancel()` ends it like the
/// end of the stream (0), and later reads throw.
final class StallingMemorySource: MediaSource {
    let base: MemorySource
    /// A read is blocked.
    let isBlocked = Atomic<Bool>(false)
    private let stalls = Atomic<Bool>(false)
    private let cancelled = Atomic<Bool>(false)

    init(_ base: MemorySource) {
        self.base = base
    }

    var url: URL { base.url }
    var isSeekable: Bool { base.isSeekable }
    var length: Int64? { base.length }

    func stall() {
        stalls.store(true, ordering: .releasing)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        if cancelled.load(ordering: .acquiring) { throw CancellationError() }
        guard stalls.load(ordering: .acquiring) else { return try base.read(into: buffer, at: offset) }
        while !cancelled.load(ordering: .acquiring) {
            isBlocked.store(true, ordering: .releasing)
            Thread.sleep(forTimeInterval: 0.001)
        }
        return 0
    }

    func cancel() {
        cancelled.store(true, ordering: .releasing)
    }
}

/// Hands a source and its demuxer to the thread that cancels them.
// @unchecked: that thread only calls `cancel()`, which `MediaSource` and `Demuxer` allow from any thread.
struct CancelTarget: @unchecked Sendable {
    let source: any MediaSource
    let demuxer: any Demuxer
}
