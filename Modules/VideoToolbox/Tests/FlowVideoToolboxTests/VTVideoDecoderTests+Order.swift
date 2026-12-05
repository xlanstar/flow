@testable import FlowVideoToolbox
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

/// Display order from POC and PTS repair on real streams.
extension VTVideoDecoderTests {
    /// HEVC with 4 B-frames in a pyramid and an open GOP (CRA at frame 30), muxed with PTS = DTS: frames come out in
    /// display order, each taking the DTS of its position. Frame N has luma 16 + 3N.
    @Test func ptsEqualToDTSPlaysInDisplayOrder() async throws {
        let clip = try await open("hevc-bpyramid-pts-dts.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        var packets = 0
        while var packet = try clip.demuxer.readPacket() {
            #expect(packet.pts == packet.dts)
            packet.generation = 1
            try decoder.decode(packet)
            packets += 1
        }
        try decoder.drain()

        let frames = sink.snapshot
        #expect(packets == 60)
        #expect(try frames.map(Self.centerLuma) == (0..<60).map { 16 + 3 * $0 }, "Display order")
        #expect(frames.map(\.pts) == (0..<60).map { MediaTime(value: $0, timescale: 30) }, "Increasing PTS")
    }

    /// Packets without PTS or DTS are decoded; their frames count from zero by duration.
    @Test func packetsWithoutTimestampsAreTimed() async throws {
        let clip = try await open("hevc-bpyramid-pts-dts.mp4")
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        while let packet = try clip.demuxer.readPacket() {
            try decoder.decode(Packet(
                trackIndex: packet.trackIndex, pts: nil, dts: nil, duration: packet.duration, isKeyframe: packet.isKeyframe,
                bytes: packet.bytes, owner: packet.owner
            ))
        }
        try decoder.drain()
        let frames = sink.snapshot
        #expect(try frames.map(Self.centerLuma) == (0..<60).map { 16 + 3 * $0 })
        #expect(frames.map(\.pts) == (0..<60).map { MediaTime(value: $0, timescale: 30) })
    }

    /// FFmpeg's parser gives POC in display order; the CRA starts the second epoch, its leading pictures in it.
    @Test func pictureOrderFollowsPOC() async throws {
        let clip = try await open("hevc-bpyramid-pts-dts.mp4")
        let parser = try PictureParser(clip.format)
        var orders: [DisplayOrder] = []
        while let packet = try clip.demuxer.readPacket() {
            orders.append(parser.picture(of: packet.bytes).order)
        }
        #expect(orders.prefix(3).map(\.poc) == [0, 1, 6])
        #expect(orders.sorted().map(\.poc) == (0..<60).map(Int32.init))
        let cra = try #require(orders.firstIndex { $0.poc == 30 })
        #expect(orders.map(\.epoch) == Array(repeating: 1, count: cra) + Array(repeating: 2, count: 60 - cra))
        #expect(orders[cra + 1].poc < 30, "A leading picture")
    }

    /// The demuxer's reorder depth up to the DPB's 16 frames, which also stands in for none; none for ProRes and VP9.
    @Test func reorderDepthFromTheFormat() {
        func format(_ codec: CodecID, _ depth: Int?) -> VideoFormat {
            VideoFormat(codec: codec, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 64, height: 64), reorderDepth: depth)
        }
        #expect(VTVideoDecoder.reorderDepth(format(.h264, 2)) == 2)
        #expect(VTVideoDecoder.reorderDepth(format(.hevc, 0)) == 0)
        #expect(VTVideoDecoder.reorderDepth(format(.hevc, 40)) == VTVideoDecoder.maxReorderDepth)
        #expect(VTVideoDecoder.reorderDepth(format(.h264, nil)) == VTVideoDecoder.maxReorderDepth, "Unknown")
        #expect(VTVideoDecoder.reorderDepth(format(.prores, nil)) == 0, "Intra-only")
        #expect(VTVideoDecoder.reorderDepth(format(.vp9, nil)) == 0, "Decode order")
    }

    private static func centerLuma(_ frame: VideoFrame) throws -> Int {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let row = base + CVPixelBufferGetHeightOfPlane(buffer, 0) / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        return Int(row.load(fromByteOffset: CVPixelBufferGetWidthOfPlane(buffer, 0) / 2, as: UInt8.self))
    }
}
