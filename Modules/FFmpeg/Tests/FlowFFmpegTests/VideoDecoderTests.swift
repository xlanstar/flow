@testable import FlowFFmpeg
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libavutil
import Synchronization
import Testing

/// Records pushed frames; keeps the buffers of the first `buffersKept` only, so decoding never runs out of them.
final class RecordingFrameSink: FrameSink {
    // @unchecked: the buffer is only read after decoding.
    struct Frame: @unchecked Sendable {
        var pts: MediaTime
        var generation: UInt32
        var color: ColorInfo
        var geometry: FrameGeometry
        var pixelFormat: OSType
        var size: PixelSize
        var hasSurface: Bool
        var buffer: CVPixelBuffer?
    }

    let buffersKept: Int
    let frames = Mutex<[Frame]>([])

    init(buffersKept: Int = 1) {
        self.buffersKept = buffersKept
    }

    func push(_ frame: VideoFrame) {
        let buffer = frame.pixelBuffer
        let count = frames.withLock { $0.count }
        let recorded = Frame(
            pts: frame.pts, generation: frame.generation, color: frame.color, geometry: frame.geometry,
            pixelFormat: CVPixelBufferGetPixelFormatType(buffer),
            size: PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
            hasSurface: CVPixelBufferGetIOSurface(buffer) != nil, buffer: count < buffersKept ? buffer : nil
        )
        frames.withLock { $0.append(recorded) }
    }

    func framesInFlightDidDecrease() {}

    var snapshot: [Frame] { frames.withLock { $0 } }
}

/// libavcodec software decoding into IOSurface-backed buffers (docs/architecture/engine.md#decoding).
struct VideoDecoderTests {
    let factory = FFmpegVideoDecoderFactory()
    static let everyLayout = Set(VideoPixelFormat.allCases)

    struct Clip {
        let demuxer: any Demuxer
        let format: VideoFormat
        let track: Int
    }

    func open(_ fixture: Fixture) throws -> Clip {
        let demuxer = try FFmpegDemuxerFactory().make(fixture.source(), opener: NoMediaOpener())
        let track = try #require(demuxer.tracks.first { if case .video = $0.format { true } else { false } })
        guard case .video(let format) = track.format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([track.index])
        return Clip(demuxer: demuxer, format: format, track: track.index)
    }

    func feed(_ clip: Clip, to decoder: any VideoDecoder, generation: UInt32, limit: Int = .max) throws {
        var fed = 0
        while fed < limit, var packet = try clip.demuxer.readPacket() {
            guard packet.trackIndex == clip.track else { continue }
            packet.generation = generation
            try decoder.decode(packet)
            fed += 1
        }
    }

    func format(_ codec: CodecID, depth: Int = 8, chroma: ChromaFormat? = .yuv420, matrix: MatrixCoefficients = .bt709) -> VideoFormat {
        VideoFormat(
            codec: codec, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: chroma == .monochrome ? nil : depth,
            size: PixelSize(width: 1920, height: 1080), color: ColorInfo(matrix: matrix)
        )
    }

    // MARK: Negotiation

    @Test(arguments: [
        (CodecID.h264, 8, ChromaFormat.yuv420, VideoPixelFormat.yuv420p),
        (.h264, 10, .yuv422, .yuv422p10),
        (.h264, 8, .monochrome, .yuv420p),
        (.hevc, 8, .monochrome, .gray),
        (.hevc, 10, .monochrome, .gray10le),
        (.hevc, 12, .monochrome, .gray12le),
        (.hevc, 10, .yuv444, .yuv444p10),
        (.hevc, 12, .yuv420, .yuv420p12),
        (.vp9, 12, .yuv444, .yuv444p12),
        (.vp9, 8, .yuv444, .yuv444p),
        (.vp8, 8, .yuv420, .yuv420p),
        (.mpeg2Video, 8, .yuv422, .yuv422p),
    ])
    func decodesToPlanarLayouts(_ codec: CodecID, _ depth: Int, _ chroma: ChromaFormat, _ expected: VideoPixelFormat) throws {
        let source = format(codec, depth: depth, chroma: chroma)
        #expect(factory.support(for: source, accepting: Self.everyLayout) == .software)
        #expect(try FFmpegVideoDecoder.outputFormat(for: source, accepting: Self.everyLayout) == expected)
    }

    /// RGB (the identity matrix, no chroma format) decodes to planar G, B, R.
    @Test(arguments: [(CodecID.h264, 8, VideoPixelFormat.gbrp), (.hevc, 10, .gbrp10), (.vp9, 8, .gbrp), (.vp9, 12, .gbrp12)])
    func decodesRGBToPlanarGBR(_ codec: CodecID, _ depth: Int, _ expected: VideoPixelFormat) throws {
        let source = format(codec, depth: depth, chroma: nil, matrix: .identity)
        #expect(factory.support(for: source, accepting: Self.everyLayout) == .software)
        #expect(try FFmpegVideoDecoder.outputFormat(for: source, accepting: Self.everyLayout) == expected)
    }

    @Test func declinesWhatItCannotWrite() {
        let every = Self.everyLayout
        #expect(factory.support(for: format(.h264), accepting: [.nv12]) == .none(reason: "no accepted layout for 8-bit 4:2:0"))
        #expect(factory.support(for: format(.hevc, depth: 14), accepting: every) == .none(reason: "no accepted layout for 14-bit 4:2:0"))
        // libavcodec writes 12-bit H.264 to the 12-bit layouts, but no sample verifies it.
        #expect(factory.support(for: format(.h264, depth: 12), accepting: every) == .none(reason: "H.264 above 10-bit is not supported"))
        #expect(factory.support(for: format(.h264, depth: 12, chroma: nil, matrix: .identity), accepting: every)
            == .none(reason: "H.264 above 10-bit is not supported"))
        #expect(factory.support(for: format(.hevc, depth: 10, chroma: .monochrome), accepting: [.gray10])
            == .none(reason: "no accepted layout for 10-bit 4:0:0"), "gray10 has its samples in the high bits")
        #expect(factory.support(for: format(.h264, chroma: nil, matrix: .identity), accepting: [.yuv444p])
            == .none(reason: "no accepted layout for 8-bit RGB"))
        #expect(factory.support(for: format(.hevc, depth: 14, chroma: nil, matrix: .identity), accepting: every)
            == .none(reason: "no accepted layout for 14-bit RGB"))
        #expect(factory.support(for: format(.h264, chroma: nil), accepting: every) == .none(reason: "unknown chroma format"))
        #expect(factory.support(for: format(.prores), accepting: every) == .none(reason: "no prores decoder"))
    }

    @Test(arguments: [
        (AV_PIX_FMT_YUV420P, VideoPixelFormat?.some(.yuv420p)),
        (AV_PIX_FMT_YUVJ420P, .yuv420p),
        (AV_PIX_FMT_YUV422P, .yuv422p),
        (AV_PIX_FMT_YUV444P, .yuv444p),
        (AV_PIX_FMT_YUV420P10LE, .yuv420p10),
        (AV_PIX_FMT_YUV444P10LE, .yuv444p10),
        (AV_PIX_FMT_NV12, .nv12),
        (AV_PIX_FMT_P010LE, .p010),
        (AV_PIX_FMT_GRAY8, .gray),
        (AV_PIX_FMT_GRAY10LE, .gray10le),
        (AV_PIX_FMT_GRAY12LE, .gray12le),
        (AV_PIX_FMT_YUV420P10BE, nil),
        (AV_PIX_FMT_YUV420P12LE, .yuv420p12),
        (AV_PIX_FMT_YUV444P12LE, .yuv444p12),
        (AV_PIX_FMT_YUV420P14LE, nil),
        (AV_PIX_FMT_P016LE, nil),
        (AV_PIX_FMT_YUVA420P, nil),
        (AV_PIX_FMT_GBRP, .gbrp),
        (AV_PIX_FMT_GBRP10LE, .gbrp10),
        (AV_PIX_FMT_GBRP12LE, .gbrp12),
        (AV_PIX_FMT_GBRAP, nil),
        (AV_PIX_FMT_RGB24, nil),
        (AV_PIX_FMT_YUV440P, nil),
    ])
    func mapsLibavcodecPixelFormats(_ format: AVPixelFormat, _ expected: VideoPixelFormat?) {
        #expect(VideoPixelFormat(format) == expected)
    }

    // MARK: Decoding

    @Test(arguments: [
        (Fixture.h264AAC, VideoPixelFormat.yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
        (.hevc10AAC, .yuv420p10, VideoPixelFormat.yuv420p10.cvPixelFormat(range: .limited)),
        (.h264Gray, .yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
        (.hevcGray, .gray, kCVPixelFormatType_OneComponent8),
        (.hevc10Gray, .gray10le, VideoPixelFormat.gray10le.cvPixelFormat(range: .limited)),
        (.vp9OpusWebM, .yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
        (.vp8WebM, .yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
        (.mpeg2MKV, .yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
        (.mpeg4MP4, .yuv420p, kCVPixelFormatType_420YpCbCr8Planar),
    ])
    func decodesEveryFrameInOrder(_ fixture: Fixture, _ layout: VideoPixelFormat, _ pixelFormat: OSType) throws {
        let clip = try open(fixture)
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputFormat == layout)
        #expect(decoder.outputIsNative)
        try feed(clip, to: decoder, generation: 7)
        try decoder.drain()
        #expect(decoder.framesInFlight == 0)

        let frames = sink.snapshot
        // Matroska stores milliseconds.
        #expect(frames.count == 60)
        #expect(frames.map { ($0.pts.seconds * 30).rounded() } == (0..<60).map(Double.init), "Increasing PTS, every frame once")
        #expect(frames.allSatisfy { $0.generation == 7 })
        #expect(!frames.contains { !$0.hasSurface }, "IOSurface-backed")
        #expect(frames.allSatisfy { $0.pixelFormat == pixelFormat })
        #expect(frames.allSatisfy { $0.size == PixelSize(width: 320, height: 180) })
        #expect(frames.allSatisfy { $0.color == clip.format.color && $0.geometry == clip.format.geometry })
    }

    /// Lossless clips of the chroma pattern decode to exactly its codes (scripts/make-fixtures.sh).
    @Test(arguments: [
        (Fixture.hevcYUV422, VideoPixelFormat.yuv422p),
        (.hevc10YUV422, .yuv422p10),
        (.hevcYUV444, .yuv444p),
        (.hevc10YUV444, .yuv444p10),
        (.h264TenBitYUV422, .yuv422p10),
        (.vp9YUV444WebM, .yuv444p),
        (.hevc12YUV422, .yuv422p12),
        // The RGB pattern: G, B, R where Y', Cb, Cr go.
        (.h264GBR, .gbrp),
        (.hevcGBR, .gbrp),
        (.hevc10GBR, .gbrp10),
        (.vp9GBRWebM, .gbrp),
        (.vp9TenBitGBRWebM, .gbrp10),
    ])
    func planesHoldTheSourceCodes(_ fixture: Fixture, _ layout: VideoPixelFormat) throws {
        let clip = try open(fixture)
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputFormat == layout)
        try feed(clip, to: decoder, generation: 1, limit: 3)
        try decoder.drain()
        let buffer = try #require(sink.snapshot.first?.buffer)
        let scale = 1 << (layout.bitDepth - 8)
        let chroma = layout.planeSize(1, for: PixelSize(width: 320, height: 180))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        func sample(_ plane: Int, _ x: Int, _ y: Int) -> Int {
            let row = CVPixelBufferGetBaseAddressOfPlane(buffer, plane).unsafelyUnwrapped + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            return layout.bytesPerSample == 2 ? Int(row.load(fromByteOffset: x * 2, as: UInt16.self)) : Int(row.load(fromByteOffset: x, as: UInt8.self))
        }
        #expect((0..<180).allSatisfy { y in sample(0, 7, y) == scale * (60 + y / 2) })
        #expect((0..<chroma.width).allSatisfy { x in sample(1, x, 5) == scale * (x.isMultiple(of: 2) ? 80 : 176) })
        #expect((0..<chroma.width).allSatisfy { x in sample(2, x, chroma.height - 1) == scale * (x.isMultiple(of: 2) ? 176 : 80) })
    }

    @Test func flushDropsPendingFramesAndSeekResumes() throws {
        let clip = try open(.h264VideoOnly)
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        try feed(clip, to: decoder, generation: 1, limit: 20)
        decoder.flush()
        let afterFlush = sink.snapshot.count
        #expect(afterFlush < 20, "Delayed frames are discarded, not pushed")

        try clip.demuxer.seek(to: MediaTime(seconds: 1), mode: .keyframe)
        try feed(clip, to: decoder, generation: 2)
        try decoder.drain()
        let resumed = sink.snapshot.dropFirst(afterFlush)
        #expect(resumed.allSatisfy { $0.generation == 2 })
        #expect(resumed.map(\.pts) == (30..<60).map { MediaTime(value: $0, timescale: 30) })
    }

    /// docs/architecture/engine.md#frame-budget: frame threads past the first plus the codec's reorder bound; at no point
    /// does the decoder hold more, so `drain` pushes no more.
    @Test(arguments: [(Fixture.h264VideoOnly, 16), (.vp9YUV444WebM, 0), (.mpeg2MKV, 1)])
    func outputDelayBoundsWhatDrainPushes(_ fixture: Fixture, _ reorder: Int) throws {
        let clip = try open(fixture)
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        let threads = min(Int(FFmpegVideoDecoder.playbackThreads), ProcessInfo.processInfo.activeProcessorCount)
        #expect(decoder.outputDelay == threads - 1 + reorder)
        #expect(decoder.outputDelay <= VideoDecoderLimits.maxOutputDelay)
        var fed = 0
        while var packet = try clip.demuxer.readPacket() {
            guard packet.trackIndex == clip.track else { continue }
            packet.generation = 1
            try decoder.decode(packet)
            fed += 1
            #expect(fed - sink.snapshot.count <= decoder.outputDelay)
        }
        let beforeDrain = sink.snapshot.count
        try decoder.drain()
        #expect(sink.snapshot.count - beforeDrain <= decoder.outputDelay)
        #expect(sink.snapshot.count == fed)
        let background = try factory.makeBackground(clip.format, accepting: Self.everyLayout, heldFrames: 4, sink: sink)
        #expect(background.outputDelay == reorder)
    }

    /// Discardable packets (before an edit list's start) are decoded as references but produce no frame.
    @Test func discardablePacketsAreNotOutput() throws {
        let clip = try open(.h264VideoOnly)
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        var dropped: Set<MediaTime> = []
        var all: Set<MediaTime> = []
        var index = 0
        while let packet = try clip.demuxer.readPacket() {
            let pts = try #require(packet.pts)
            all.insert(pts)
            // The first GOP's first packets in decode order, as an edit list starting inside it marks them.
            let discard = index < 3
            if discard { dropped.insert(pts) }
            index += 1
            try decoder.decode(Packet(
                trackIndex: packet.trackIndex, pts: packet.pts, dts: packet.dts, duration: packet.duration,
                isKeyframe: packet.isKeyframe, isDiscardable: discard, bytes: packet.bytes, owner: packet.owner, padding: packet.padding
            ))
        }
        try decoder.drain()
        let pts = sink.snapshot.map(\.pts)
        #expect(Set(pts) == all.subtracting(dropped))
        #expect(pts == pts.sorted())
    }

    /// The thumbnail cycle (docs/architecture/engine.md#thumbnails): one keyframe in, drained, gives that frame.
    @Test func backgroundDecoderDecodesLoneKeyframes() throws {
        let clip = try open(.vp9YUV444WebM)
        let sink = RecordingFrameSink()
        let decoder = try factory.makeBackground(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        for (index, seconds) in [1.2, 0.2].enumerated() {
            try clip.demuxer.seek(to: MediaTime(seconds: seconds), mode: .keyframe)
            var packet = try #require(try clip.demuxer.readPacket())
            #expect(packet.isKeyframe)
            packet.generation = UInt32(index)
            try decoder.decode(packet)
            try decoder.drain()
            decoder.flush()
            #expect(sink.snapshot.filter { $0.generation == UInt32(index) }.map(\.pts) == [packet.pts].compactMap(\.self))
        }
    }

    /// Frames keep their buffers after the decoder is gone; the buffers return to nobody but CoreVideo.
    @Test func framesOutliveTheDecoder() throws {
        let clip = try open(.h264VideoOnly)
        let sink = RecordingFrameSink()
        var decoder: (any VideoDecoder)? = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        try feed(clip, to: #require(decoder), generation: 1, limit: 30)
        let weak = try Weak(#require(decoder as? FFmpegVideoDecoder))
        decoder = nil
        #expect(weak.object == nil)
        let buffer = try #require(sink.snapshot.first?.buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        #expect(CVPixelBufferGetBaseAddressOfPlane(buffer, 0) != nil)
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    }

    // MARK: Track mapping

    /// Formats that carry no chroma format of their own get the one their specification fixes or MPEG-2's sequence
    /// extension states.
    /// MPEG-2 in Matroska without CodecPrivate: from the first keyframe. MPEG-4 Part 2 in MP4: the size from the video
    /// object layer header.
    @Test(arguments: [Fixture.vp8WebM, .mpeg2MKV, .mpeg4MP4])
    func completesTheFormat(_ fixture: Fixture) throws {
        let clip = try open(fixture)
        #expect(clip.format.chromaFormat == .yuv420)
        #expect(clip.format.bitDepth == 8 && clip.format.chromaBitDepth == 8)
        #expect(clip.format.size == PixelSize(width: 320, height: 180))
    }

    @Test func mpeg2SequenceExtension() {
        let header: [UInt8] = [0, 0, 1, 0xB3, 0x14, 0x00, 0xB4, 0x13, 0xFF, 0xFF, 0xE0, 0x18]
        func sequence(chroma: UInt8) -> [UInt8] {
            header + [0, 0, 1, 0xB5, 0x14, 0x80 | chroma << 1, 0x01, 0x00, 0x01, 0x00]
        }
        #expect(MPEG2Header.chromaFormat(sequence(chroma: 1)) == .yuv420)
        #expect(MPEG2Header.chromaFormat(sequence(chroma: 2)) == .yuv422)
        #expect(MPEG2Header.chromaFormat(sequence(chroma: 3)) == .yuv444)
        #expect(MPEG2Header.chromaFormat(header) == nil, "MPEG-1 has no sequence extension")
    }
}
