@testable import FlowDav1d
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Foundation
import Testing

/// dav1d decoding into IOSurface-backed buffers (docs/architecture/engine.md#decoding).
struct Dav1dVideoDecoderTests {
    let factory = Dav1dVideoDecoderFactory()
    static let everyLayout = Set(VideoPixelFormat.allCases)
    static let size = PixelSize(width: 320, height: 180)

    func format(depth: Int = 8, chroma: ChromaFormat? = .yuv420, matrix: MatrixCoefficients = .bt709, codec: CodecID = .av1) -> VideoFormat {
        VideoFormat(
            codec: codec, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: chroma == .monochrome ? nil : depth,
            size: PixelSize(width: 1920, height: 1080), color: ColorInfo(matrix: matrix)
        )
    }

    func decodeAll(_ clip: Clip, decoder: any VideoDecoder, generation: UInt32 = 1) throws {
        for packet in try clip.packets(generation: generation) {
            try decoder.decode(packet)
        }
        try decoder.drain()
    }

    // MARK: Negotiation

    @Test(arguments: [
        (8, ChromaFormat.yuv420, VideoPixelFormat.yuv420p),
        (10, .yuv420, .yuv420p10),
        (8, .yuv422, .yuv422p),
        (10, .yuv422, .yuv422p10),
        (8, .yuv444, .yuv444p),
        (10, .yuv444, .yuv444p10),
        (8, .monochrome, .gray),
        (10, .monochrome, .gray10le),
        (12, .yuv420, .yuv420p12),
        (12, .yuv444, .yuv444p12),
    ])
    func decodesToPlanarLayouts(_ depth: Int, _ chroma: ChromaFormat, _ expected: VideoPixelFormat) throws {
        let source = format(depth: depth, chroma: chroma)
        #expect(factory.support(for: source, accepting: Self.everyLayout) == .software)
        #expect(try Dav1dVideoDecoder.outputFormat(for: source, accepting: Self.everyLayout) == expected)
    }

    @Test func declinesWhatItCannotWrite() {
        let every = Self.everyLayout
        #expect(factory.support(for: format(), accepting: [.nv12]) == .none(reason: "no accepted layout for 8-bit 4:2:0"))
        #expect(factory.support(for: format(depth: 12), accepting: [.yuv420p10]) == .none(reason: "no accepted layout for 12-bit 4:2:0"))
        #expect(factory.support(for: format(depth: 10, chroma: .monochrome), accepting: [.gray10])
            == .none(reason: "no accepted layout for 10-bit 4:0:0"), "gray10 has its samples in the high bits")
        #expect(factory.support(for: format(chroma: nil, matrix: .identity), accepting: [.yuv444p])
            == .none(reason: "no accepted layout for 8-bit RGB"))
        #expect(factory.support(for: format(depth: 12, chroma: nil, matrix: .identity), accepting: [.gbrp10])
            == .none(reason: "no accepted layout for 12-bit RGB"))
        #expect(factory.support(for: format(chroma: nil), accepting: every) == .none(reason: "unknown chroma format"))
        #expect(factory.support(for: format(codec: .vp9), accepting: every) == .none(reason: "vp9 is not supported"))
    }

    /// dav1d's rules hold for every layout at sizes that are not multiples of anything.
    @Test(arguments: [
        PixelSize(width: 1, height: 1),
        PixelSize(width: 321, height: 181),
        PixelSize(width: 1920, height: 1080),
        PixelSize(width: 3840, height: 2160),
    ])
    func poolsMeetDav1dLayoutRules(_ size: PixelSize) throws {
        for layout in VideoPixelFormat.allCases where PicturePool.dav1dLayout(layout) != nil {
            _ = try PicturePool(layout: layout, range: .limited, size: size, surfaces: 4)
        }
    }

    // MARK: Decoding

    @Test(arguments: [
        (Clip.main, VideoPixelFormat.yuv420p),
        (.tenBitHDR10, .yuv420p10),
        (.grain, .yuv420p),
        (.yuv444, .yuv444p),
        (.tenBitYUV422, .yuv422p10),
        (.gray, .gray),
        (.gbr, .gbrp),
        (.twelveBit, .yuv420p12),
        (.tenBitGray, .gray10le),
    ])
    func decodesEveryFrameInOrder(_ clip: Clip, _ layout: VideoPixelFormat) throws {
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputFormat == layout)
        #expect(decoder.outputIsNative)
        #expect(decoder.framesInFlight == 0)
        try decodeAll(clip, decoder: decoder, generation: 7)

        let frames = sink.snapshot
        #expect(frames.count == 60)
        #expect(frames.map { ($0.pts.seconds * 30).rounded() } == (0..<60).map(Double.init), "Increasing PTS, every frame once")
        #expect(frames.allSatisfy { $0.generation == 7 })
        #expect(!frames.contains { !$0.hasSurface }, "IOSurface-backed")
        #expect(frames.allSatisfy { $0.pixelFormat == layout.cvPixelFormat(range: clip.format.color.range) })
        #expect(frames.allSatisfy { $0.size == Self.size })
        #expect(frames.allSatisfy { $0.color == clip.format.color })
    }

    /// Lossless clips of the chroma pattern decode to exactly its codes (scripts/make-fixtures.sh).
    /// The RGB clip holds the pattern as G, B, R where Y', Cb, Cr go.
    @Test(arguments: [(Clip.yuv444, VideoPixelFormat.yuv444p), (.tenBitYUV422, .yuv422p10), (.twelveBit, .yuv420p12), (.gbr, .gbrp)])
    func planesHoldTheSourceCodes(_ clip: Clip, _ layout: VideoPixelFormat) throws {
        let sink = RecordingFrameSink()
        let decoder = try factory.make(clip.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        try decodeAll(clip, decoder: decoder)
        let buffer = try #require(sink.snapshot.first?.buffer)
        let scale = 1 << (layout.bitDepth - 8)
        let chroma = layout.planeSize(1, for: Self.size)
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
        let sink = RecordingFrameSink()
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        let packets = try Clip.main.packets()
        for packet in packets.prefix(20) {
            try decoder.decode(packet)
        }
        decoder.flush()
        let afterFlush = sink.snapshot.count
        #expect(afterFlush < 20, "Delayed frames are discarded, not pushed")

        // The keyframe at 1 s, as a seek lands; its temporal unit carries the sequence header dav1d dropped on flush.
        for var packet in packets.dropFirst(30) {
            packet.generation = 2
            try decoder.decode(packet)
        }
        try decoder.drain()
        let resumed = sink.snapshot.dropFirst(afterFlush)
        #expect(resumed.allSatisfy { $0.generation == 2 })
        #expect(resumed.map { ($0.pts.seconds * 30).rounded() } == (30..<60).map(Double.init))
    }

    /// docs/architecture/engine.md#frame-budget: dav1d holds at most its frame delay after a call, so `drain` pushes no more.
    @Test func outputDelayBoundsWhatDrainPushes() throws {
        let sink = RecordingFrameSink()
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        #expect(decoder.outputDelay <= VideoDecoderLimits.maxOutputDelay)
        var fed = 0
        var mostHeld = 0
        for packet in try Clip.main.packets() {
            try decoder.decode(packet)
            fed += 1
            mostHeld = max(mostHeld, fed - sink.snapshot.count)
        }
        #expect(mostHeld <= decoder.outputDelay)
        let beforeDrain = sink.snapshot.count
        try decoder.drain()
        #expect(sink.snapshot.count - beforeDrain <= decoder.outputDelay)
        #expect(sink.snapshot.count == fed)
        let background = try factory.makeBackground(Clip.main.format, accepting: Self.everyLayout, heldFrames: 4, sink: sink)
        #expect(background.outputDelay <= 1)
    }

    /// Discardable packets (before an edit list's start) are decoded as references but produce no frame.
    @Test func discardablePacketsAreNotOutput() throws {
        let sink = RecordingFrameSink()
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        for (index, packet) in try Clip.main.packets().enumerated() {
            try decoder.decode(Packet(
                trackIndex: packet.trackIndex, pts: packet.pts, dts: packet.dts, duration: packet.duration,
                isKeyframe: packet.isKeyframe, isDiscardable: index < 3, bytes: packet.bytes, owner: packet.owner
            ))
        }
        try decoder.drain()
        #expect(sink.snapshot.map { ($0.pts.seconds * 30).rounded() } == (3..<60).map(Double.init))
    }

    /// dav1d releases every packet it wrapped, from whichever of its threads, once it lets go.
    @Test func releasesEveryPacket() throws {
        var owners: [() -> AnyObject?] = []
        do {
            let sink = RecordingFrameSink()
            let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
            for packet in try Clip.main.packets() {
                try decoder.decode(packet)
                owners.append { [weak owner = packet.owner as AnyObject] in owner }
            }
            try decoder.drain()
        }
        #expect(owners.allSatisfy { $0() == nil })
    }

    /// Playback applies the film grain the stream signals; thumbnails skip it.
    @Test func playbackAppliesFilmGrain() throws {
        func firstFrame(background: Bool) throws -> [UInt8] {
            let sink = RecordingFrameSink()
            let format = Clip.grain.format
            let decoder = background
                ? try factory.makeBackground(format, accepting: Self.everyLayout, heldFrames: 4, sink: sink)
                : try factory.make(format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
            try decodeAll(.grain, decoder: decoder)
            let buffer = try #require(sink.snapshot.first?.buffer)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            return (0..<Self.size.height).flatMap { y in (0..<Self.size.width).map { x in base.load(fromByteOffset: y * stride + x, as: UInt8.self) } }
        }
        let grained = try firstFrame(background: false)
        let plain = try firstFrame(background: true)
        let differing = zip(grained, plain).count { $0 != $1 }
        #expect(differing > grained.count / 10, "The clip's weak grain changes about a quarter of the luma samples")
    }

    /// docs/architecture/engine.md#thread-classes: dav1d's workers start at the default QoS, whatever thread creates the
    /// decoder, so below the Video decode thread (user-initiated).
    @Test func workersRunBelowTheVideoDecodeThread() throws {
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: RecordingFrameSink())
        // Workers name themselves once running.
        try decodeAll(.main, decoder: decoder)
        let workers = threadPriorities(named: "dav1d-worker")
        #expect(workers.count >= decoder.outputDelay)
        let userInitiated: Int32 = 37
        #expect(workers.allSatisfy { $0 < userInitiated })
    }

    // MARK: Failures

    @Test func exhaustingThePoolThrows() throws {
        // Keeps every buffer, as a display that never lets go would; the pool has none for the core.
        let sink = RecordingFrameSink(buffersKept: .max)
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 0, sink: sink)
        #expect(throws: Dav1dError.unsupported("surface pool exhausted")) {
            try decodeAll(.main, decoder: decoder)
        }
    }

    @Test func pictureSizeOtherThanTheTrackThrows() throws {
        var format = Clip.main.format
        format.size = PixelSize(width: 640, height: 360)
        let decoder = try factory.make(format, accepting: Self.everyLayout, heldFrames: 8, sink: RecordingFrameSink())
        #expect(throws: Dav1dError.unsupported("picture size is not the track's 640×360")) {
            try decodeAll(.main, decoder: decoder)
        }
    }

    /// A corrupt packet costs no other packet's frame, wherever it comes: first, between frames dav1d still holds, or last,
    /// just before the drain.
    @Test(arguments: [0, 20, 60])
    func corruptPacketsAreSkipped(at index: Int) throws {
        let sink = RecordingFrameSink()
        let decoder = try factory.make(Clip.main.format, accepting: Self.everyLayout, heldFrames: 8, sink: sink)
        let garbage = PacketBytes(Data(repeating: 0xFF, count: 64))
        var packets = try Clip.main.packets()
        packets.insert(Packet(
            trackIndex: 0, pts: .zero, dts: .zero, duration: nil, isKeyframe: true, bytes: UnsafeRawBufferPointer(garbage.bytes), owner: garbage
        ), at: index)
        for packet in packets { try decoder.decode(packet) }
        try decoder.drain()
        #expect(sink.snapshot.map { ($0.pts.seconds * 30).rounded() } == (0..<60).map(Double.init))
    }
}
