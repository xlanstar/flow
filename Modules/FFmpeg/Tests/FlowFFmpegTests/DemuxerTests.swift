@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libavcodec
import Synchronization
import Testing

struct DemuxerTests {
    let factory = FFmpegDemuxerFactory()

    func open(_ fixture: Fixture) throws -> any Demuxer {
        try factory.make(fixture.source(), opener: NoMediaOpener())
    }

    func videoFormat(_ demuxer: any Demuxer) throws -> VideoFormat {
        let track = try #require(demuxer.tracks.first { if case .video = $0.format { true } else { false } })
        guard case .video(let format) = track.format else { throw UnexpectedTrack() }
        return format
    }

    /// FFmpeg's `MKTAG`: the first character in the low byte.
    func fourcc(_ tag: String) -> UInt32 {
        tag.utf8.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Reads to EOF; packets grouped by track.
    func readAll(_ demuxer: any Demuxer) throws -> [Int: [Packet]] {
        var packets: [Int: [Packet]] = [:]
        while let packet = try demuxer.readPacket() {
            packets[packet.trackIndex, default: []].append(packet)
        }
        return packets
    }

    /// Content signatures: WAV gives way to formats that start with a WAV header (99), MP3 frame sync adds to the
    /// extension (52).
    @Test(arguments: Fixture.allCases)
    func probeMatchesTheContent(_ fixture: Fixture) throws {
        #expect(try factory.probe(fixture.source()) > .fileExtension)
    }

    @Test func probeRejectsOtherData() {
        let noise = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
        #expect(factory.probe(MemorySource(data: noise, name: "noise.bin")) == .unsupported)
        #expect(factory.probe(MemorySource(data: Data(), name: "empty.mp4")) == .unsupported)
    }

    /// Packets read ahead come back from `readPacket` first, in order, then reading goes on; a seek drops them.
    @Test func readAheadKeepsOrder() throws {
        let expected = try readAll(open(.h264AAC)).values.map(\.count).reduce(0, +)
        let demuxer = try #require(try open(.h264AAC) as? FFmpegDemuxer)
        var reads = 0
        let found = try demuxer.readAhead(limit: 64) { _ in
            reads += 1
            return reads == 5
        }
        #expect(found != nil)
        var order: [(Int, MediaTime?)] = []
        while let packet = try demuxer.readPacket() { order.append((packet.trackIndex, packet.pts)) }
        #expect(order.count == expected)
        let reference = try open(.h264AAC)
        for (index, (track, pts)) in order.enumerated() {
            let packet = try #require(try reference.readPacket(), "packet \(index)")
            #expect(packet.trackIndex == track && packet.pts == pts)
        }

        let seeking = try #require(try open(.h264AAC) as? FFmpegDemuxer)
        _ = try seeking.readAhead(limit: 8) { _ in false }
        try seeking.seek(to: .zero, mode: .keyframe)
        #expect(try readAll(seeking).values.map(\.count).reduce(0, +) == expected, "Read again after the seek, not from the queue")
    }

    /// After `cancel()`, reads and seeks throw `.cancelled`.
    @Test func cancelStopsReading() throws {
        let demuxer = try open(.h264AAC)
        _ = try demuxer.readPacket()
        demuxer.cancel()
        #expect(throws: FFmpegError.cancelled) { try demuxer.readPacket() }
        #expect(throws: FFmpegError.cancelled) { try demuxer.seek(to: .zero, mode: .keyframe) }
    }

    /// A read blocked on I/O that the cancelled source ends like the end of the stream throws `.cancelled`, not EOF.
    @Test(.timeLimit(.minutes(1))) func cancelEndsABlockedRead() throws {
        let source = try StallingMemorySource(Fixture.h264AAC.source())
        let demuxer = try factory.make(source, opener: NoMediaOpener())
        // Audio from 1.9 s lies past the 64 KiB read while opening: the blocked read is the first of a packet, so
        // libavformat sees the end of the stream rather than a short packet.
        demuxer.setEnabledTracks([1])
        try demuxer.seek(to: MediaTime(seconds: 1.9), mode: .keyframe)
        source.stall()
        let media = CancelTarget(source: source, demuxer: demuxer)
        Thread {
            while !source.isBlocked.load(ordering: .acquiring) { Thread.sleep(forTimeInterval: 0.001) }
            // As `PacketSource.cancel()`: the demuxer first, so it is cancelled when the read returns.
            media.demuxer.cancel()
            media.source.cancel()
        }.start()
        #expect(throws: FFmpegError.cancelled) { while try demuxer.readPacket() != nil {} }
    }

    /// ProRes has no configuration record; the fourcc gives the sampling.
    @Test(arguments: [(Fixture.proRes422HQ, "apch", ChromaFormat.yuv422, 10), (.proRes4444, "ap4h", .yuv444, 12)])
    func proResTrackFields(_ fixture: Fixture, tag: String, chroma: ChromaFormat, depth: Int) throws {
        let video = try videoFormat(open(fixture))
        #expect(video.codec == .prores)
        #expect(video.codecTag == fourcc(tag))
        #expect(video.chromaFormat == chroma)
        #expect(video.bitDepth == depth && video.chromaBitDepth == depth)
        #expect(video.size == PixelSize(width: 320, height: 180))
        #expect(video.color.matrix == .bt709 && video.color.range == .limited)
        #expect(video.extradata.isEmpty)
        #expect(TrackMapping.proRes(fourcc("avc1")) == nil)
    }

    @Test func h264TrackFields() throws {
        let demuxer = try open(.h264AAC)
        #expect(demuxer.tracks.count == 2)
        let video = try videoFormat(demuxer)
        #expect(video.codec == .h264)
        #expect(video.codecTag == fourcc("avc1"))
        #expect(video.profile == 100)
        #expect(video.bitDepth == 8)
        #expect(video.chromaFormat == .yuv420)
        #expect(video.chromaBitDepth == 8)
        #expect(video.size == PixelSize(width: 320, height: 180))
        #expect(video.color == ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited, chromaLocation: .left))
        #expect(video.geometry == .identity)
        #expect(video.frameRate == FrameRate(30))
        #expect(video.fieldOrder == .progressive, "frame_mbs_only_flag")
        #expect(video.extradata.first == 1, "avcC record")
        #expect(demuxer.tracks[0].duration == MediaTime(seconds: 2))
        #expect(demuxer.tracks[0].isDefault)

        guard case .audio(let audio) = demuxer.tracks[1].format else {
            Issue.record("track 1 is not audio")
            return
        }
        #expect(audio.codec == .aac)
        #expect(audio.codecTag == fourcc("mp4a"))
        #expect(audio.sampleRate == 48_000)
        // MP4 gives AAC's positions only in the AudioSpecificConfig, which the decoder reads.
        #expect(audio.channelLayout == .unknown(count: 2))
        #expect(audio.blockAlign == nil)
        #expect(!audio.extradata.isEmpty)
        #expect(demuxer.tracks[1].duration == MediaTime(seconds: 2))
    }

    @Test func hevcMain10() throws {
        let video = try videoFormat(open(.hevc10AAC))
        #expect(video.codec == .hevc)
        #expect(video.profile == 2)
        #expect(video.bitDepth == 10)
        #expect(video.chromaFormat == .yuv420)
        #expect(video.chromaBitDepth == 10)
        #expect(video.color.primaries == .bt709)
        #expect(video.extradata.first == 1, "hvcC record")
    }

    @Test func monochromeFromSPS() throws {
        let video = try videoFormat(open(.h264Gray))
        #expect(video.profile == 100)
        #expect(video.chromaFormat == .monochrome)
        #expect(video.chromaBitDepth == nil)
    }

    /// RGB has no chroma format: H.264 and HEVC code it as 4:4:4 with the identity matrix, VP9 in its own color space.
    @Test(arguments: [(Fixture.h264GBR, 8), (.hevcGBR, 8), (.hevc10GBR, 10), (.vp9GBRWebM, 8), (.vp9TenBitGBRWebM, 10)])
    func rgbHasNoChromaFormat(_ fixture: Fixture, depth: Int) throws {
        let video = try videoFormat(open(fixture))
        #expect(video.isRGB)
        #expect(video.chromaFormat == nil && video.chromaBitDepth == nil)
        #expect(video.bitDepth == depth)
        #expect(video.color.matrix == .identity && video.color.range == .full)
    }

    @Test func hdr10MetadataFromSEI() throws {
        let video = try videoFormat(open(.hevc10HDR10))
        #expect(video.color.primaries == .bt2020)
        #expect(video.color.transfer == .smpte2084)
        let hdr = try #require(video.hdr)
        // x265 `master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400`.
        #expect(hdr == HDRMetadata(
            displayPrimaries: [SIMD2(0.68, 0.32), SIMD2(0.265, 0.69), SIMD2(0.15, 0.06), SIMD2(0.3127, 0.329)],
            displayLuminance: 0.0001...1000,
            maxCLL: 1000,
            maxFALL: 400
        ))
    }

    @Test func sdrHasNoHDRMetadata() throws {
        #expect(try videoFormat(open(.hevc10AAC)).hdr == nil)
    }

    @Test func colorFromVUIWithoutColrBox() throws {
        let video = try videoFormat(open(.h264VideoOnly))
        #expect(video.color == ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited, chromaLocation: .left))
    }

    @Test func rotationFromDisplayMatrix() throws {
        let video = try videoFormat(open(.h264Rotate90))
        #expect(video.geometry == FrameGeometry(rotation: .clockwise90))
    }

    @Test func sampleAspectRatio() throws {
        let video = try videoFormat(open(.h264SAR))
        #expect(video.geometry.pixelAspectRatio == PixelAspectRatio(4, 3))
        #expect(video.geometry.displaySize(for: video.size) == PixelSize(width: 427, height: 180))
    }

    @Test func profileIsTheBitstreamValue() {
        // AV_PROFILE_H264_CONSTRAINED_BASELINE: Baseline with constraint_set1_flag.
        #expect(TrackMapping.profile(66 | 1 << 9, codec: .h264) == 66)
        #expect(TrackMapping.profile(2, codec: .hevc) == 2)
        #expect(TrackMapping.profile(AV_PROFILE_UNKNOWN, codec: .h264) == nil)
    }

    @Test(arguments: [
        // (xx, xy, yx, yy) of the display matrix → clockwise rotation, mirrored
        ([1.0, 0, 0, 1], Rotation.none, false),
        ([0, 1, -1, 0], .clockwise90, false),
        ([-1, 0, 0, -1], .clockwise180, false),
        ([0, -1, 1, 0], .clockwise270, false),
        ([-1, 0, 0, 1], .none, true),
        ([0, -1, -1, 0], .clockwise90, true),
    ])
    func orientation(_ matrix: [Double], _ rotation: Rotation, _ mirrored: Bool) {
        let result = TrackMapping.orientation(xx: matrix[0], xy: matrix[1], yx: matrix[2], yy: matrix[3])
        #expect(result.0 == rotation)
        #expect(result.1 == mirrored)
    }

    @Test func readsEveryPacket() throws {
        let demuxer = try open(.h264AAC)
        demuxer.setEnabledTracks([0, 1])
        let packets = try readAll(demuxer)
        let video = try #require(packets[0])
        #expect(video.count == 60)
        #expect(packets[1]?.count == 95)
        #expect(video.filter(\.isKeyframe).compactMap(\.pts) == [0, 0.5, 1, 1.5].map { MediaTime(seconds: $0) })
        // Decode order: dts increases; pts covers every frame exactly once.
        let dts = video.compactMap(\.dts)
        #expect(dts == dts.sorted())
        #expect(Set(video.compactMap(\.pts)) == Set((0..<60).map { MediaTime(value: $0, timescale: 30) }))
        #expect(video.allSatisfy { !$0.bytes.isEmpty && $0.owner is FFmpegBuffer && $0.padding >= 64 })
        #expect(try demuxer.readPacket() == nil, "EOF stays EOF")
    }

    /// The edit list's AAC priming and the last packet's padding reach the contract fields, not only FFmpeg side data.
    @Test func audioTrimFromTheEditList() throws {
        let demuxer = try open(.h264AAC)
        demuxer.setEnabledTracks([1])
        let audio = try #require(readAll(demuxer)[1])
        let first = try #require(audio.first)
        let last = try #require(audio.last)
        #expect(first.isDiscardable)
        #expect(first.trim == SampleTrim(start: 1024))
        #expect(last.trim == SampleTrim(end: 256))
        #expect(audio.dropFirst().dropLast().allSatisfy { !$0.isDiscardable && $0.trim == .none })
    }

    @Test func disabledTracksAreSkipped() throws {
        let demuxer = try open(.h264AAC)
        demuxer.setEnabledTracks([1])
        let packets = try readAll(demuxer)
        #expect(packets.keys.sorted() == [1])
        #expect(packets[1]?.count == 95)
    }

    @Test func onlyAudioAndOnlyVideo() throws {
        let audioOnly = try open(.alacAudioOnly)
        #expect(audioOnly.tracks.count == 1)
        guard case .audio(let format) = audioOnly.tracks[0].format else {
            Issue.record("not audio")
            return
        }
        #expect(format.codec == .alac)
        audioOnly.setEnabledTracks([0])
        #expect(try readAll(audioOnly)[0]?.count == 24)

        let videoOnly = try open(.h264VideoOnly)
        #expect(videoOnly.tracks.count == 1)
        videoOnly.setEnabledTracks([0])
        #expect(try readAll(videoOnly)[0]?.count == 60)
    }

    @Test(arguments: [SeekMode.keyframe, .exact])
    func seekLandsOnPrecedingKeyframe(_ mode: SeekMode) throws {
        let demuxer = try open(.h264AAC)
        demuxer.setEnabledTracks([0, 1])
        _ = try demuxer.readPacket()
        try demuxer.seek(to: MediaTime(seconds: 1.2), mode: mode)
        let packets = try readAll(demuxer)
        let video = try #require(packets[0])
        #expect(video.first?.isKeyframe == true)
        #expect(video.first?.pts == MediaTime(seconds: 1))
        #expect(video.count == 30)
        // Audio resumes at or shortly before the video keyframe (whole AAC packets), not at the start.
        let audioStart = try #require(packets[1]?.first?.pts)
        #expect(audioStart.seconds > 0.85 && audioStart.seconds <= 1.03, "audio starts at \(audioStart)")

        try demuxer.seek(to: .zero, mode: mode)
        #expect(try demuxer.readPacket()?.pts == .zero)
    }

    @Test func seekPastEndReachesEOF() throws {
        let demuxer = try open(.h264VideoOnly)
        demuxer.setEnabledTracks([0])
        try demuxer.seek(to: MediaTime(seconds: 10), mode: .keyframe)
        // Lands on the last keyframe or at EOF, never crashes.
        let packets = try readAll(demuxer)[0] ?? []
        #expect(packets.count <= 15)
    }

    @Test func garbageFailsToOpen() {
        let garbage = Data(repeating: 0xAB, count: 10_000)
        #expect(throws: FFmpegError.self) {
            try factory.make(MemorySource(data: garbage, name: "garbage.mp4"), opener: NoMediaOpener())
        }
    }

    @Test(arguments: [0.02, 0.5, 0.9])
    func truncatedFileEndsOrThrows(_ fraction: Double) throws {
        let data = try Fixture.h264AAC.data()
        let truncated = MemorySource(data: data.prefix(Int(Double(data.count) * fraction)), name: "truncated.mp4")
        do {
            let demuxer = try factory.make(truncated, opener: NoMediaOpener())
            demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
            var count = 0
            while try demuxer.readPacket() != nil { count += 1 }
            #expect(count < 155)
        } catch {
            #expect(error is FFmpegError)
        }
    }

    @Test func corruptBytesNeverCrash() throws {
        var data = try Fixture.h264AAC.data()
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for _ in 0..<200 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let index = Int(state >> 33) % data.count
            data[index] ^= UInt8(truncatingIfNeeded: state >> 17) | 1
        }
        do {
            let demuxer = try factory.make(MemorySource(data: data), opener: NoMediaOpener())
            demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
            while try demuxer.readPacket() != nil {}
        } catch {
            #expect(error is FFmpegError)
        }
    }

    @Test func sourceErrorsSurface() throws {
        struct Failing: MediaSource {
            let url = URL(filePath: "/failing.mp4")
            var isSeekable: Bool { true }
            var length: Int64? { 1000 }
            func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
                throw CocoaError(.fileReadUnknown)
            }
        }
        #expect(throws: FFmpegError.self) { try factory.make(Failing(), opener: NoMediaOpener()) }
    }
}

/// MP4's average rate is the timestamps' mean; the nominal one replaces it when they agree, not the field rate.
@Test func frameRateKeepsTheNominalTerms() {
    let ntsc = AVRational(num: 24_000, den: 1001)
    #expect(TrackMapping.frameRate(average: AVRational(num: 1_532_115_000, den: 63_901_963), nominal: ntsc) == FrameRate(24_000, 1001))
    #expect(TrackMapping.frameRate(average: AVRational(num: 30_000, den: 1001), nominal: AVRational(num: 60_000, den: 1001)) == FrameRate(30_000, 1001))
    #expect(TrackMapping.frameRate(average: AVRational(num: 24, den: 1), nominal: ntsc) == FrameRate(24))
    #expect(TrackMapping.frameRate(average: AVRational(num: 0, den: 1), nominal: ntsc) == FrameRate(24_000, 1001))
    #expect(TrackMapping.frameRate(average: AVRational(num: 0, den: 0), nominal: AVRational(num: 0, den: 0)) == nil)
}
