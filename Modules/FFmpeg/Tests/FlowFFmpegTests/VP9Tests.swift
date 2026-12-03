@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libavformat
import Testing

/// VP9's format and `vpcC` from the first keyframe's header (docs/architecture/modules.md#ffmpeg).
struct VP9Tests {
    let factory = FFmpegDemuxerFactory()

    func open(_ fixture: Fixture) throws -> any Demuxer {
        try factory.make(fixture.source(), opener: NoMediaOpener())
    }

    // MARK: Header

    /// A keyframe's uncompressed header up to the frame size (VP9 Bitstream Specification §6.2), zero padded.
    struct Header {
        var profile = 0
        var keyframe = true
        var showExisting = false
        var twelveBit = false
        var colorSpace = 2
        var fullRange = false
        var subsampling = (horizontal: 1, vertical: 1)
        var width = 1920
        var height = 1080

        var bytes: [UInt8] {
            var bits: [Int] = []
            func put(_ value: Int, _ count: Int) {
                for shift in (0..<count).reversed() { bits.append(value >> shift & 1) }
            }
            put(2, 2)
            put(profile & 1, 1)
            put(profile >> 1, 1)
            if profile == 3 { put(0, 1) }
            put(showExisting ? 1 : 0, 1)
            put(keyframe ? 0 : 1, 1)
            put(1, 1) // show_frame
            put(0, 1) // error_resilient_mode
            put(0x498342, 24)
            if profile >= 2 { put(twelveBit ? 1 : 0, 1) }
            put(colorSpace, 3)
            let hasSubsampling = profile == 1 || profile == 3
            if colorSpace != 7 {
                put(fullRange ? 1 : 0, 1)
                if hasSubsampling {
                    put(subsampling.horizontal, 1)
                    put(subsampling.vertical, 1)
                    put(0, 1)
                }
            } else if hasSubsampling {
                put(0, 1)
            }
            put(width - 1, 16)
            put(height - 1, 16)
            bits += Array(repeating: 0, count: 64 - bits.count % 8)
            return stride(from: 0, to: bits.count, by: 8).map { start in
                UInt8(bits[start..<(start + 8)].reduce(0) { $0 << 1 | $1 })
            }
        }
    }

    func parse(_ bytes: [UInt8]) -> VP9Header? {
        bytes.withUnsafeBytes { VP9Header(packet: $0) }
    }

    @Test func profile0Header() {
        #expect(parse(Header().bytes) == VP9Header(
            profile: 0, bitDepth: 8, chromaFormat: .yuv420, matrix: .bt709, range: .limited, size: PixelSize(width: 1920, height: 1080)
        ))
    }

    @Test func highBitDepthAndSubsampling() {
        let twelve = parse(Header(profile: 2, twelveBit: true, colorSpace: 5, fullRange: true, width: 3840, height: 2160).bytes)
        #expect(twelve == VP9Header(
            profile: 2, bitDepth: 12, chromaFormat: .yuv420, matrix: .bt2020NCL, range: .full, size: PixelSize(width: 3840, height: 2160)
        ))
        let yuv440 = parse(Header(profile: 1, colorSpace: 1, subsampling: (0, 1)).bytes)
        #expect(yuv440?.chromaFormat == .subsampled(log2Horizontal: 0, log2Vertical: 1))
        #expect(yuv440?.matrix == .bt470bg && yuv440?.bitDepth == 8)
        let yuv444 = parse(Header(profile: 3, subsampling: (0, 0)).bytes)
        #expect(yuv444?.chromaFormat == .yuv444 && yuv444?.bitDepth == 10)
    }

    @Test func rgbHasNoChromaFormat() {
        let rgb = parse(Header(profile: 1, colorSpace: 7).bytes)
        #expect(rgb?.chromaFormat == nil && rgb?.matrix == .identity && rgb?.range == .full)
        #expect(parse(Header(profile: 0, colorSpace: 7).bytes) == nil, "RGB needs profile 1 or 3")
    }

    @Test func onlyKeyframes() {
        #expect(parse(Header(keyframe: false).bytes) == nil)
        #expect(parse(Header(showExisting: true).bytes) == nil)
        #expect(parse([0x00] + Header().bytes.dropFirst()) == nil, "frame marker")
        #expect(parse(Array(Header().bytes.prefix(6))) == nil, "truncated")
    }

    /// Annex B: frame sizes in little-endian after the marker byte, which also ends the index.
    @Test func superframeHeaderIsTheFirstFrames() {
        let keyframe = Header(width: 640, height: 360).bytes
        let hidden = Header(keyframe: false).bytes + [0xAA, 0xBB]
        // Two frames, two bytes per size.
        let marker: UInt8 = 0b1100_1001
        let index = [marker, UInt8(keyframe.count), 0, UInt8(hidden.count), 0, marker]
        let superframe = keyframe + hidden + index
        superframe.withUnsafeBytes { #expect(VP9Header.firstFrameLength($0) == keyframe.count) }
        #expect(parse(superframe)?.size == PixelSize(width: 640, height: 360))

        let mismatched = keyframe + hidden + [0x00] + index.dropFirst()
        mismatched.withUnsafeBytes { #expect(VP9Header.firstFrameLength($0) == mismatched.count, "Not an index") }
        let hiddenFirst = hidden + keyframe + [marker, UInt8(hidden.count), 0, UInt8(keyframe.count), 0, marker]
        #expect(parse(hiddenFirst) == nil, "Only the first frame is read")
    }

    // MARK: Configuration record

    @Test func levelFromSizeAndRate() {
        #expect(VP9Header.level(size: PixelSize(width: 320, height: 180), frameRate: FrameRate(30)) == 11)
        #expect(VP9Header.level(size: PixelSize(width: 1920, height: 1080), frameRate: FrameRate(30)) == 40)
        #expect(VP9Header.level(size: PixelSize(width: 3840, height: 2160), frameRate: FrameRate(60)) == 51)
        #expect(VP9Header.level(size: PixelSize(width: 1920, height: 1080), frameRate: nil) == 40, "Picture size alone")
        #expect(VP9Header.level(size: PixelSize(width: 16_384, height: 16_384), frameRate: nil) == nil)
    }

    @Test func configurationRecord() {
        var format = VideoFormat(
            codec: .vp9, profile: 2, level: 51, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: 10,
            size: PixelSize(width: 3840, height: 2160),
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .left)
        )
        #expect(VP9Header.configurationRecord(format) == [1, 0, 0, 0, 2, 51, 0xA1, 9, 16, 9, 0, 0])
        format.chromaFormat = .subsampled(log2Horizontal: 0, log2Vertical: 1)
        #expect(VP9Header.configurationRecord(format) == nil, "vpcC has no 4:4:0")
        (format.chromaFormat, format.color.matrix) = (nil, .identity)
        #expect(VP9Header.configurationRecord(format)?[6] == 0xA7, "RGB is 4:4:4")
    }

    /// The container's color wins; the header fills what it leaves unspecified.
    @Test func headerFillsWhatTheContainerLacks() {
        let header = VP9Header(
            profile: 0, bitDepth: 8, chromaFormat: .yuv420, matrix: .smpte170m, range: .full, size: PixelSize(width: 640, height: 480)
        )
        let bare = VideoFormat(codec: .vp9, chromaFormat: nil, chromaBitDepth: nil, size: .zero, frameRate: FrameRate(30))
        let filled = TrackMapping.vp9(bare, header: header, hasRange: false)
        #expect(filled.profile == 0 && filled.bitDepth == 8 && filled.chromaFormat == .yuv420 && filled.chromaBitDepth == 8)
        #expect(filled.size == PixelSize(width: 640, height: 480) && filled.level == 30)
        #expect(filled.color == ColorInfo(matrix: .smpte170m, range: .full))
        #expect(filled.extradata == [1, 0, 0, 0, 0, 30, 0x83, 2, 2, 6, 0, 0])

        var tagged = bare
        tagged.color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited)
        tagged.size = PixelSize(width: 320, height: 180)
        let kept = TrackMapping.vp9(tagged, header: header, hasRange: true)
        #expect(kept.color == tagged.color && kept.size == tagged.size)
    }

    // MARK: Demuxer

    /// The `vpcC` box libavformat's muxer wrote: everything but its color is lost on reading.
    func storedRecord(_ fixture: Fixture) throws -> [UInt8] {
        let data = try fixture.data()
        let box = try #require(data.firstRange(of: Data("vpcC".utf8)))
        return Array(data[box.upperBound..<(box.upperBound + 12)])
    }

    @Test(arguments: [
        (Fixture.vp9AAC, 0, 8, ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited)),
        (.vp9TenBitPQ, 2, 10, ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)),
    ])
    func trackFromTheFirstKeyframe(_ fixture: Fixture, profile: Int, depth: Int, color: ColorInfo) throws {
        let demuxer = try open(fixture)
        let track = try #require(demuxer.tracks.first)
        guard case .video(let video) = track.format else { throw UnexpectedTrack() }
        #expect(video.codec == .vp9)
        #expect(video.profile == profile && video.level == 11)
        #expect(video.bitDepth == depth && video.chromaBitDepth == depth && video.chromaFormat == .yuv420)
        #expect(video.size == PixelSize(width: 320, height: 180))
        #expect(video.color == color)
        #expect(video.frameRate == FrameRate(30))
        #expect(try video.extradata == storedRecord(fixture), "Rebuilt as written")
    }

    /// Track and DTS of every packet as libavformat reads the fixture, without `FFmpegDemuxer`'s read-ahead.
    func libavformatOrder(_ fixture: Fixture) throws -> [(track: Int, dts: Int64)] {
        let io = try MediaSourceIO(source: fixture.source(), interrupt: FFmpegInterrupt())
        var context = avformat_alloc_context()
        context?.pointee.pb = io.context
        context?.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
        try #require(avformat_open_input(&context, fixture.rawValue, nil, nil) >= 0)
        defer { avformat_close_input(&context) }
        var packet = av_packet_alloc()
        defer { av_packet_free(&packet) }
        var order: [(Int, Int64)] = []
        while av_read_frame(context, packet) >= 0, let read = packet?.pointee {
            order.append((Int(read.stream_index), read.dts))
            av_packet_unref(packet)
        }
        return order
    }

    /// Opening reads ahead past the AAC priming packet to the keyframe; `readPacket` returns those packets first, in
    /// libavformat's order. A seek drops them.
    @Test func packetsReadAheadComeFirstInOrder() throws {
        let demuxer = try open(.vp9AAC)
        demuxer.setEnabledTracks([0, 1])
        var packets: [Packet] = []
        while let packet = try demuxer.readPacket() { packets.append(packet) }
        #expect(packets.prefix(2).map(\.trackIndex) == [1, 0], "Audio before the keyframe")
        let reference = try libavformatOrder(.vp9AAC)
        #expect(packets.map(\.trackIndex) == reference.map(\.track))
        // libavformat's DTS in each stream's time base: 1/15360 for video, 1/48000 for audio.
        let timeBases: [Int32] = [15_360, 48_000]
        #expect(packets.map(\.dts) == reference.map { MediaTime(value: $0.dts, timescale: timeBases[$0.track]) })
        let superframes = packets.filter { $0.trackIndex == 0 && VP9Header.firstFrameLength($0.bytes) < $0.bytes.count }
        #expect(superframes.count > 4, "Alt-ref frames hidden in superframes")

        let seeking = try open(.vp9AAC)
        seeking.setEnabledTracks([0, 1])
        try seeking.seek(to: MediaTime(seconds: 1), mode: .keyframe)
        var video: Packet?
        while video == nil, let packet = try seeking.readPacket() {
            if packet.trackIndex == 0 { video = packet }
        }
        #expect(video?.isKeyframe == true && video?.pts == MediaTime(seconds: 1), "Read again from the seek, not from the queue")
    }
}
