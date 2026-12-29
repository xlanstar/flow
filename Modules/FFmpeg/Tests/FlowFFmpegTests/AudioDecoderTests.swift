@_spi(Benchmark) @testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libavutil
import Testing

struct AudioDecoderTests {
    struct Decoded {
        var sink: CollectingSink
        var format: AudioFormat
    }

    /// Decodes the first audio track of `fixture` into `output`.
    func decode(_ fixture: Fixture, output: PCMFormat, seekTo seek: MediaTime? = nil) throws -> Decoded {
        let demuxer = try FFmpegDemuxerFactory().make(fixture.source(), opener: NoMediaOpener())
        let track = try #require(demuxer.tracks.first { if case .audio = $0.format { true } else { false } })
        guard case .audio(let format) = track.format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([track.index])
        let factory = FFmpegAudioDecoderFactory()
        #expect(factory.support(for: format) == .software)
        let sink = CollectingSink(channelCount: output.channelCount)
        let decoder = try factory.make(format, output: output, sink: sink)
        if let seek {
            // Decode a little, then seek and flush like the engine does.
            for _ in 0..<5 {
                if let packet = try demuxer.readPacket() { try decoder.decode(packet) }
            }
            try demuxer.seek(to: seek, mode: .exact)
            decoder.flush()
            sink.reset()
        }
        while let packet = try demuxer.readPacket() {
            try decoder.decode(packet)
        }
        try decoder.drain()
        return Decoded(sink: sink, format: format)
    }

    /// `start`: MP3 starts after the encoder delay of the LAME header, as in libavformat's timeline.
    @Test(arguments: [
        (Fixture.h264AAC, 48_000, 0.0),
        (.hevc10AAC, 48_000, 0),
        (.alacAudioOnly, 48_000, 0),
        (.h264AAC, 44_100, 0),
        (.h264AACMKV, 48_000, 0),
        (.vp9OpusWebM, 48_000, 0),
        (.vorbisAudioOnly, 48_000, 0),
        (.flacAudioOnly, 48_000, 0),
        (.mp3AudioOnly, 48_000, 1105.0 / 48_000),
        (.pcmAudioOnly, 48_000, 0),
        (.ac3Surround, 48_000, 0),
        (.ac3SurroundTS, 48_000, 0),
        (.eac3SurroundMKV, 48_000, 0),
        (.dtsSurroundMKV, 48_000, 0),
        (.trueHDSurroundMKV, 48_000, 0),
        (.pcmBlurayM2TS, 48_000, 0),
    ])
    func sampleCountMatchesDuration(_ fixture: Fixture, _ rate: Int, _ start: Double) throws {
        let output = PCMFormat(sampleRate: rate, channelCount: 2)
        let decoded = try decode(fixture, output: output)
        let expected = 2 * rate
        // AAC priming is trimmed from the side data; allow resampler and padding slack of one packet.
        #expect(abs(decoded.sink.frameCount - expected) <= 1100, "Got \(decoded.sink.frameCount) frames, expected ≈ \(expected)")
        let first = try #require(decoded.sink.timestamps.first)
        #expect(first.frame == 0)
        #expect(abs(first.pts.seconds - start) < 0.002, "Priming must be trimmed; first pts \(first.pts)")
    }

    /// LATM in MPEG-TS signals no priming: every frame of 1024 samples comes out, timed from the first.
    @Test func latmDecodesEveryFrame() throws {
        let decoded = try decode(.h264AACLATMTS, output: PCMFormat(sampleRate: 48_000, channelCount: 2))
        #expect(decoded.format.codec == CodecID("aac_latm"))
        #expect(decoded.sink.frameCount == 95 * 1024, "2 s and the priming, in whole frames")
        #expect(decoded.sink.timestamps.first?.frame == 0)
        #expect(decoded.sink.timestamps.allSatisfy { abs($0.pts.seconds - Double($0.frame) / 48_000) < 0.0001 }, "Timed on")
    }

    @Test func interleavedFloatSine() throws {
        let decoded = try decode(.alacAudioOnly, output: PCMFormat(sampleRate: 48_000, channelCount: 2))
        let samples = decoded.sink.samples
        // ffmpeg's sine source has amplitude 1/8; its mono → stereo upmix is −3 dB per channel.
        let peak = samples.map(abs).max() ?? 0
        #expect(abs(peak - 0.125 / Float(2).squareRoot()) < 0.005)
        for frame in stride(from: 0, to: samples.count, by: 2) where samples[frame] != samples[frame + 1] {
            Issue.record("Channels differ at frame \(frame / 2)")
            break
        }
    }

    /// 5.1 with the sine in the center only: the stereo downmix puts it in both channels at −3 dB.
    @Test(arguments: [Fixture.ac3Surround, .ac3SurroundTS, .eac3SurroundMKV, .dtsSurroundMKV, .trueHDSurroundMKV, .pcmBlurayM2TS])
    func surroundDownmixesToStereo(_ fixture: Fixture) throws {
        let decoded = try decode(fixture, output: PCMFormat(sampleRate: 48_000, channelCount: 2))
        #expect(decoded.format.channelLayout.channelCount == 6)
        let samples = decoded.sink.samples
        let peak = samples.map(abs).max() ?? 0
        #expect(abs(peak - 0.125 / Float(2).squareRoot()) < 0.01, "Peak \(peak)")
        let difference = stride(from: 0, to: samples.count, by: 2).map { abs(samples[$0] - samples[$0 + 1]) }.max() ?? 0
        #expect(difference < 0.002, "Left and right differ by \(difference)")
    }

    @Test func downmixToMono() throws {
        let decoded = try decode(.h264AAC, output: PCMFormat(sampleRate: 48_000, channelCount: 1))
        #expect(abs(decoded.sink.frameCount - 96_000) <= 1100)
    }

    @Test func decodeAfterSeekStartsNearTarget() throws {
        let decoded = try decode(.h264AAC, output: PCMFormat(sampleRate: 48_000, channelCount: 2), seekTo: MediaTime(seconds: 1))
        let first = try #require(decoded.sink.timestamps.first)
        #expect(abs(first.pts.seconds - 1) < 0.05)
        #expect(abs(decoded.sink.frameCount - 48_000) <= 2100)
    }

    @Test func flushThenContinue() throws {
        let demuxer = try FFmpegDemuxerFactory().make(Fixture.h264AAC.source(), opener: NoMediaOpener())
        guard case .audio(let format) = demuxer.tracks[1].format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([1])
        let sink = CollectingSink(channelCount: 2)
        let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 44_100, channelCount: 2), sink: sink)
        for _ in 0..<10 {
            try decoder.decode(#require(try demuxer.readPacket()))
        }
        try decoder.drain()
        decoder.flush()
        try demuxer.seek(to: .zero, mode: .exact)
        let before = sink.frameCount
        while let packet = try demuxer.readPacket() {
            try decoder.decode(packet)
        }
        #expect(sink.frameCount - before > 80_000, "Decoding resumes after drain + flush")
    }

    /// 95 packets of 1024 frames, minus 1024 of priming and 256 of padding: exactly the 2 s of the clip.
    @Test func primingAndPaddingAreTrimmed() throws {
        let decoded = try decode(.h264AAC, output: PCMFormat(sampleRate: 48_000, channelCount: 2))
        #expect(decoded.sink.frameCount == 96_000)
        #expect(decoded.sink.timestamps.first?.pts == .zero)
    }

    /// Packets from another demuxer: the decoder reads only the contract fields (trim, discard, padding). With padding
    /// the bytes are referenced and every owner is released with the decoder; without, libavcodec copies them.
    @Test(arguments: [(64, true), (0, true), (64, false)])
    func foreignPackets(padding: Int32, keepsTrim: Bool) throws {
        let demuxer = try FFmpegDemuxerFactory().make(Fixture.h264AAC.source(), opener: NoMediaOpener())
        guard case .audio(let format) = demuxer.tracks[1].format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([1])
        let sink = CollectingSink(channelCount: 2)
        var owners: [Weak] = []
        do {
            let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
            while let packet = try demuxer.readPacket() {
                let owner = PacketBytes(Data(packet.bytes) + Data(count: Int(padding)))
                owners.append(Weak(owner))
                try owner.bytes.withUnsafeBytes { bytes in
                    try decoder.decode(Packet(
                        trackIndex: packet.trackIndex, pts: packet.pts, dts: packet.dts, duration: packet.duration,
                        isKeyframe: packet.isKeyframe, isDiscardable: keepsTrim && packet.isDiscardable,
                        bytes: UnsafeRawBufferPointer(rebasing: bytes.prefix(packet.bytes.count)), owner: owner,
                        trim: keepsTrim ? packet.trim : .none, padding: padding
                    ))
                }
            }
            try decoder.drain()
        }
        #expect(sink.frameCount == (keepsTrim ? 96_000 : 96_000 + 1024 + 256))
        #expect(owners.allSatisfy { $0.object == nil }, "libavcodec releases every owner")
    }

    /// FFmpegDemuxer's packets lend their AVBufferRef: the decoder neither unrefs it nor keeps a reference. That it lends
    /// instead of wrapping is not observable here; `threads.Flow.AudioDecode.mallocs` gates it.
    @Test func demuxerBufferRefcountIsBalanced() throws {
        let demuxer = try FFmpegDemuxerFactory().make(Fixture.h264AAC.source(), opener: NoMediaOpener())
        guard case .audio(let format) = demuxer.tracks[1].format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([1])
        let sink = CollectingSink(channelCount: 2)
        var packets: [Packet] = []
        do {
            let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
            while let packet = try demuxer.readPacket() {
                try decoder.decode(packet)
                packets.append(packet)
            }
            try decoder.drain()
        }
        #expect(sink.frameCount == 96_000)
        let buffers = try packets.map { try #require(($0.owner as? FFmpegBuffer)?.buffer) }
        #expect(buffers.allSatisfy { av_buffer_get_ref_count($0) == 1 })
    }

    /// The track's layout places the channels for the mix down: two channels at the front stay where they are, at the
    /// front center and LFE they go to both sides at −3 dB and nowhere; a count alone gets FFmpeg's default for it.
    @Test(arguments: [
        (ChannelLayout.stereo, Float(0.5), Float(0.25)),
        (.positions([.frontCenter, .lowFrequency]), 0.3536, 0.3536),
        (.unknown(count: 2), 0.5, 0.25),
    ])
    func layoutPlacesChannels(_ layout: ChannelLayout, left: Float, right: Float) throws {
        let format = AudioFormat(codec: CodecID("pcm_f32le"), sampleRate: 48_000, channelLayout: layout, blockAlign: 8)
        let sink = CollectingSink(channelCount: 2)
        let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
        // Channel 0 at 0.5, channel 1 at 0.25.
        let samples = (0..<2048).map { $0.isMultiple(of: 2) ? Float(0.5) : 0.25 }
        let owner = PacketBytes(samples.withUnsafeBytes { Data($0) } + Data(count: 64))
        try owner.bytes.withUnsafeBytes { bytes in
            try decoder.decode(Packet(
                trackIndex: 0, pts: .zero, dts: nil, duration: nil, isKeyframe: true,
                bytes: UnsafeRawBufferPointer(rebasing: bytes.prefix(samples.count * 4)), owner: owner, padding: 64
            ))
        }
        try decoder.drain()
        let frame = try #require(sink.frameCount > 0 ? Array(sink.samples[0..<2]) : nil)
        #expect(abs(frame[0] - left) < 0.001, "left \(frame[0])")
        #expect(abs(frame[1] - right) < 0.001, "right \(frame[1])")
    }

    /// WMA is not built (docs/codecs.md#audio); `unknown` never has a decoder.
    @Test(arguments: [CodecID("wmav2"), .unknown])
    func unsupportedCodec(_ codec: CodecID) {
        let format = AudioFormat(codec: codec, sampleRate: 48_000, channelLayout: .unknown(count: 6))
        #expect(FFmpegAudioDecoderFactory().support(for: format) == .none(reason: "no \(codec) decoder"))
        #expect(throws: FFmpegError.self) {
            try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: CollectingSink(channelCount: 2))
        }
    }

    @Test func corruptPacketsAreSkipped() throws {
        let demuxer = try FFmpegDemuxerFactory().make(Fixture.h264AAC.source(), opener: NoMediaOpener())
        guard case .audio(let format) = demuxer.tracks[1].format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([1])
        let sink = CollectingSink(channelCount: 2)
        let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
        let junk = PacketBytes(Data(repeating: 0xFF, count: 300))
        try junk.bytes.withUnsafeBytes { bytes in
            try decoder.decode(Packet(trackIndex: 1, pts: .zero, dts: .zero, duration: nil, isKeyframe: true, bytes: bytes, owner: junk))
        }
        while let packet = try demuxer.readPacket() {
            try decoder.decode(packet)
        }
        #expect(sink.frameCount > 90_000)
    }
}
