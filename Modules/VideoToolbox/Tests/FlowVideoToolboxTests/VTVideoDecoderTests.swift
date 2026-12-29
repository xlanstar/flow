@testable import FlowVideoToolbox
import CoreMedia
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import IOSurface
import Synchronization
import Testing
import VideoToolbox

/// Every layout offered, as by a display that samples them all: what the factory takes regardless of the display.
extension VTVideoDecoderFactory {
    static let everyLayout = Set(VideoPixelFormat.allCases)

    func support(for format: VideoFormat) -> DecoderSupport {
        support(for: format, accepting: Self.everyLayout)
    }

    func make(_ format: VideoFormat, sink: any FrameSink) throws -> any VideoDecoder {
        try make(format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
    }

    func makeBackground(_ format: VideoFormat, sink: any FrameSink) throws -> any VideoDecoder {
        try makeBackground(format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
    }
}

/// Records pushed frames; `push` runs on VideoToolbox's callback thread.
final class RecordingSink: FrameSink {
    let frames = Mutex<[VideoFrame]>([])
    let decreases = Atomic<Int>(0)

    func push(_ frame: VideoFrame) {
        frames.withLock { $0.append(frame) }
    }

    func framesInFlightDidDecrease() {
        decreases.wrappingAdd(1, ordering: .relaxed)
    }

    var snapshot: [VideoFrame] { frames.withLock { $0 } }
    var count: Int { frames.withLock { $0.count } }
}

struct VTVideoDecoderTests {
    let factory = VTVideoDecoderFactory()

    @Test func warmUpCreatesASession() {
        #expect(VTVideoDecoderFactory.warmUp(), "The built-in parameter sets must stay decodable")
    }

    struct Clip {
        let demuxer: any Demuxer
        let format: VideoFormat
        let track: Int
    }

    func open(_ fixture: String) async throws -> Clip {
        let demuxer = try await AssetDemuxer(fixture: fixture)
        let track = try #require(demuxer.tracks.first)
        guard case .video(let format) = track.format else { throw MockError(description: "\(fixture): no video") }
        return Clip(demuxer: demuxer, format: format, track: track.index)
    }

    /// Feeds every remaining packet, stamped with `generation`.
    func feed(_ clip: Clip, to decoder: any VideoDecoder, generation: UInt32, limit: Int = .max) throws {
        var fed = 0
        while fed < limit, var packet = try clip.demuxer.readPacket() {
            packet.generation = generation
            try decoder.decode(packet)
            fed += 1
        }
    }

    @Test(arguments: [
        ("h264-aac.mp4", VideoPixelFormat.nv12, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true),
        ("hevc10-aac.mov", .p010, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, false),
        ("h264-rotate90.mp4", .nv12, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true),
        ("hevc10-hdr10.mp4", .p010, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, false),
        ("hevc-gray.mp4", .gray, kCVPixelFormatType_OneComponent8, true),
        ("hevc10-gray.mp4", .gray10, kCVPixelFormatType_OneComponent10, true),
        ("hevc-yuv422.mp4", .nv16, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, true),
        ("hevc10-yuv422.mp4", .p210, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, false),
        ("hevc-yuv444.mp4", .nv24, kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, true),
        ("hevc10-yuv444.mp4", .p410, kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, false),
    ])
    func decodesEveryFrameInOrder(_ fixture: String, _ layout: VideoPixelFormat, _ pixelFormat: OSType, _ native: Bool) async throws {
        let clip = try await open(fixture)
        #expect(factory.support(for: clip.format) == .hardware)
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        #expect(decoder.outputFormat == layout)
        #expect(decoder.outputIsNative == native, "10-bit but monochrome is converted from packed p420 / p422 / p444, ProRes 4444 maybe from y416")
        #expect(!decoder.usesHeldFrames, "VideoToolbox sizes its own pool")
        try feed(clip, to: decoder, generation: 7)
        try decoder.drain()

        let frames = sink.snapshot
        #expect(frames.count == 60)
        #expect(frames.map(\.pts) == (0..<60).map { MediaTime(value: $0, timescale: 30) }, "Increasing PTS, every frame once")
        #expect(frames.allSatisfy { $0.generation == 7 })
        #expect(frames.allSatisfy { CVPixelBufferGetIOSurface($0.pixelBuffer) != nil }, "IOSurface-backed")
        #expect(frames.allSatisfy { CVPixelBufferGetPixelFormatType($0.pixelBuffer) == pixelFormat })
        #expect(frames.allSatisfy { CVPixelBufferGetWidth($0.pixelBuffer) == 320 && CVPixelBufferGetHeight($0.pixelBuffer) == 180 })
        #expect(frames.allSatisfy { $0.color == clip.format.color && $0.geometry == clip.format.geometry })
        #expect(frames.first?.duration == MediaTime(value: 1, timescale: 30))
        #expect(clip.format.frameRate == FrameRate(30))
    }

    /// ProRes: 4:2:2 and 4:4:4 in VideoToolbox's 16-bit layouts; 4444 with alpha (this clip) converted from `y416`.
    @Test(.requiresVideoToolboxDecoder(for: "prores-422hq.mov", "prores-4444.mov"), arguments: [
        ("prores-422hq.mov", VideoPixelFormat.p216, kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, true),
        ("prores-4444.mov", .p416, kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, false),
    ])
    func proResDecodesEveryFrameInOrder(_ fixture: String, _ layout: VideoPixelFormat, _ pixelFormat: OSType, _ native: Bool) async throws {
        try await decodesEveryFrameInOrder(fixture, layout, pixelFormat, native)
    }

    /// VP9 through the supplemental decoder: each packet gives one frame, a superframe (an alt-ref frame hidden with a
    /// shown one) too. 10-bit is converted from the packed `p420`, as HEVC's.
    @Test(.requiresHardwareVP9, arguments: [
        ("vp9-aac.mp4", VideoPixelFormat.nv12, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true),
        ("vp9-10bit-pq.mp4", .p010, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, false),
    ])
    func vp9DecodesEveryFrameInOrder(_ fixture: String, _ layout: VideoPixelFormat, _ pixelFormat: OSType, _ native: Bool) async throws {
        try await decodesEveryFrameInOrder(fixture, layout, pixelFormat, native)
    }

    /// AV1 on the hardware decoder: each temporal unit gives one frame, hidden frames shown later too. 10-bit is converted
    /// from the packed `p420`, as HEVC's; monochrome is luma only.
    @Test(.requiresHardwareAV1, arguments: [
        ("av1-aac.mp4", VideoPixelFormat.nv12, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, true),
        ("av1-10bit-hdr10.mp4", .p010, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, false),
        ("av1-gray.mp4", .gray, kCVPixelFormatType_OneComponent8, true),
        ("av1-10bit-gray.mp4", .gray10, kCVPixelFormatType_OneComponent10, true),
    ])
    func av1DecodesEveryFrameInOrder(_ fixture: String, _ layout: VideoPixelFormat, _ pixelFormat: OSType, _ native: Bool) async throws {
        try await decodesEveryFrameInOrder(fixture, layout, pixelFormat, native)
    }

    @Test(.requiresHardwareAV1)
    func av1FlushAndSeekResume() async throws {
        let clip = try await open("av1-aac.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1, limit: 20)
        decoder.flush()
        let afterFlush = sink.count
        // A keyframe every 15 frames.
        try clip.demuxer.seek(to: MediaTime(seconds: 1), mode: .keyframe)
        try feed(clip, to: decoder, generation: 2)
        try decoder.drain()
        let resumed = sink.snapshot.dropFirst(afterFlush)
        #expect(resumed.allSatisfy { $0.generation == 2 })
        #expect(resumed.map(\.pts) == (30..<60).map { MediaTime(value: $0, timescale: 30) })
        #expect(decoder.framesInFlight == 0)
    }

    @Test(.requiresHardwareVP9)
    func vp9FlushAndSeekResume() async throws {
        let clip = try await open("vp9-aac.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1, limit: 20)
        decoder.flush()
        let afterFlush = sink.count
        try clip.demuxer.seek(to: MediaTime(seconds: 1), mode: .keyframe)
        try feed(clip, to: decoder, generation: 2)
        try decoder.drain()
        let resumed = sink.snapshot.dropFirst(afterFlush)
        #expect(resumed.allSatisfy { $0.generation == 2 })
        #expect(resumed.map(\.pts) == (30..<60).map { MediaTime(value: $0, timescale: 30) })
        #expect(decoder.framesInFlight == 0)
    }

    /// Native output: luma only (`L008`), with no chroma for VideoToolbox to fill (M4 Max).
    @Test func monochromeDecodesToLumaOnly() async throws {
        let clip = try await open("h264-gray.mp4")
        var format = clip.format
        (format.chromaFormat, format.chromaBitDepth) = (.monochrome, nil) // AssetDemuxer does not parse the SPS.
        #expect(factory.support(for: format) == .hardware)
        let sink = RecordingSink()
        let decoder = try factory.make(format, sink: sink)
        #expect(decoder.outputFormat == .gray)
        #expect(decoder.outputIsNative)
        try feed(clip, to: decoder, generation: 1)
        try decoder.drain()

        let buffer = try #require(sink.snapshot.first?.pixelBuffer)
        #expect(sink.count == 60)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8)
        #expect(!CVPixelBufferIsPlanar(buffer))
        #expect(CVPixelBufferGetIOSurface(buffer).map { IOSurfaceGetPlaneCount($0.takeUnretainedValue()) } == 0)
    }

    /// Callbacks catch up with every submission (the engine pauses decoding when its queue is full): HEVC output then
    /// arrives in decode order and must still be pushed in PTS order.
    @Test func pacedFeedingKeepsPTSOrder() async throws {
        let clip = try await open("hevc10-aac.mov")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        while var packet = try clip.demuxer.readPacket() {
            packet.generation = 1
            try decoder.decode(packet)
            usleep(2000)
        }
        try decoder.drain()
        #expect(sink.snapshot.map(\.pts) == (0..<60).map { MediaTime(value: $0, timescale: 30) })
    }

    /// Every submitted packet is in flight until its callback, including frames VideoToolbox drops or holds.
    @Test func framesInFlightReturnToZero() async throws {
        let clip = try await open("hevc10-aac.mov")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        var submitted = 0
        var observed: [Int] = []
        while var packet = try clip.demuxer.readPacket() {
            packet.generation = 1
            try decoder.decode(packet)
            submitted += 1
            observed.append(decoder.framesInFlight)
        }
        #expect(observed.enumerated().allSatisfy { (0...$0.offset + 1).contains($0.element) })
        #expect(observed.contains { $0 > 0 }, "Asynchronous decoding keeps frames in flight")
        try decoder.drain()
        #expect(decoder.framesInFlight == 0)
        #expect(sink.count == submitted)
    }

    @Test func flushStopsPushesAndSeekResumes() async throws {
        let clip = try await open("h264-video-only.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1, limit: 20)
        decoder.flush()
        #expect(decoder.framesInFlight == 0)
        let afterFlush = sink.count
        #expect(afterFlush < 20, "Delayed frames are discarded, not pushed")
        usleep(100_000)
        #expect(sink.count == afterFlush, "No pushes after flush returns")

        try clip.demuxer.seek(to: MediaTime(seconds: 1.2), mode: .exact)
        try feed(clip, to: decoder, generation: 2)
        try decoder.drain()
        let resumed = sink.snapshot.dropFirst(afterFlush)
        #expect(resumed.count == 30)
        #expect(resumed.allSatisfy { $0.generation == 2 })
        #expect(resumed.map(\.pts) == (30..<60).map { MediaTime(value: $0, timescale: 30) })
    }

    /// The thumbnail cycle (docs/architecture/engine.md#thumbnails): a background decoder gives exactly the keyframe for each
    /// keyframe packet, decoded alone and drained, and decodes the next one after `flush`.
    @Test(arguments: ["h264-video-only.mp4", "hevc10-hdr10.mp4"])
    func backgroundDecoderDecodesLoneKeyframes(_ fixture: String) async throws {
        let clip = try await open(fixture)
        let sink = RecordingSink()
        let decoder = try factory.makeBackground(clip.format, sink: sink)
        for (index, seconds) in [1.2, 0.2, 1.7].enumerated() {
            try clip.demuxer.seek(to: MediaTime(seconds: seconds), mode: .keyframe)
            var packet = try #require(try clip.demuxer.readPacket())
            #expect(packet.isKeyframe)
            packet.generation = UInt32(index)
            try decoder.decode(packet)
            try decoder.drain()
            decoder.flush()
            let frames = sink.snapshot.filter { $0.generation == UInt32(index) }
            #expect(frames.map(\.pts) == [packet.pts].compactMap(\.self), "\(seconds) s")
        }
    }

    /// Discardable packets (before an edit list's start) are decoded as references but produce no frame.
    @Test func discardablePacketsAreNotOutput() async throws {
        let clip = try await open("h264-video-only.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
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
                isKeyframe: packet.isKeyframe, isDiscardable: discard, bytes: packet.bytes, owner: packet.owner
            ))
        }
        try decoder.drain()
        let pts = sink.snapshot.map(\.pts)
        #expect(Set(pts) == all.subtracting(dropped))
        #expect(pts == pts.sorted())
        #expect(decoder.framesInFlight == 0)
    }

    @Test func packetOwnersAreReleased() async throws {
        final class Owner: Sendable {
            let bytes: Data
            init(_ bytes: Data) { self.bytes = bytes }
        }
        let clip = try await open("h264-video-only.mp4")
        let sink = RecordingSink()
        var owners: [Weak] = []
        do {
            let decoder = try factory.make(clip.format, sink: sink)
            while let packet = try clip.demuxer.readPacket() {
                // A foreign owner, so the test sees exactly when the block buffer lets go of it.
                let owner = Owner(Data(packet.bytes))
                owners.append(Weak(owner))
                try owner.bytes.withUnsafeBytes { bytes in
                    try decoder.decode(Packet(
                        trackIndex: packet.trackIndex, pts: packet.pts, dts: packet.dts, duration: packet.duration,
                        isKeyframe: packet.isKeyframe, bytes: bytes, owner: owner
                    ))
                }
            }
            try decoder.drain()
        }
        #expect(sink.count == 60)
        #expect(owners.allSatisfy { $0.object == nil }, "FreeBlock releases every owner")
    }
}

final class Weak {
    weak var object: AnyObject?
    init(_ object: AnyObject) { self.object = object }
}
