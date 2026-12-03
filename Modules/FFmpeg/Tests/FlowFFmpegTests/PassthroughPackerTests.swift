@_spi(Benchmark) @testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Testing

/// IEC 61937 bursts (PLAY-16): each starts with the preamble Pa Pb Pc Pd at a fixed repetition period, the payload
/// byte-swapped into 16-bit words, and zeros up to the next burst.
struct PassthroughPackerTests {
    struct Packed {
        var format: PCMFormat
        /// The burst stream's 16-bit words.
        var words: [UInt16]
        var timestamps: [(frame: Int, pts: MediaTime)]
    }

    static let pa: UInt16 = 0xF872
    static let pb: UInt16 = 0x4E1F

    /// Packs the first audio track of `fixture`, after seeking to `seek` and flushing like the engine.
    func pack(_ fixture: Fixture, seekTo seek: MediaTime? = nil) throws -> Packed {
        let demuxer = try FFmpegDemuxerFactory().make(fixture.source(), opener: NoMediaOpener())
        let track = try #require(demuxer.tracks.first { if case .audio = $0.format { true } else { false } })
        guard case .audio(let format) = track.format else { throw UnexpectedTrack() }
        demuxer.setEnabledTracks([track.index])
        let factory = FFmpegAudioDecoderFactory()
        let output = try #require(factory.passthroughFormat(for: format))
        let sink = CollectingSink(channelCount: output.channelCount)
        let packer = try factory.make(format, output: output, sink: sink)
        if let seek {
            for _ in 0..<5 {
                if let packet = try demuxer.readPacket() { try packer.decode(packet) }
            }
            try demuxer.seek(to: seek, mode: .exact)
            packer.flush()
            sink.reset()
        }
        while let packet = try demuxer.readPacket() {
            try packer.decode(packet)
        }
        try packer.drain()
        let words = try sink.samples.map { sample in
            let word = try #require(Int16(exactly: sample * 32_768), "Burst samples are exact 16-bit words; got \(sample)")
            return UInt16(bitPattern: word)
        }
        return Packed(format: output, words: words, timestamps: sink.timestamps)
    }

    @Test(arguments: [
        (CodecID.ac3, 48_000, PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: .ac3)),
        (.ac3, 44_100, PCMFormat(sampleRate: 44_100, channelCount: 2, passthrough: .ac3)),
        (.eac3, 48_000, PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .eac3)),
        (.dts, 48_000, PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: .dts)),
        (.truehd, 96_000, PCMFormat(sampleRate: 192_000, channelCount: 8, passthrough: .truehd)),
    ])
    func burstFormat(_ codec: CodecID, _ rate: Int, _ expected: PCMFormat) {
        let format = AudioFormat(codec: codec, sampleRate: rate, channelLayout: .unknown(count: 6))
        #expect(FFmpegAudioDecoderFactory().passthroughFormat(for: format) == expected)
    }

    /// AAC has no IEC 61937 passthrough here; DTS above 48 kHz is DTS-HD, whose core rate the track does not give.
    @Test(arguments: [(CodecID.aac, 48_000), (.dts, 96_000), (.truehd, 44_100)])
    func noBurstFormat(_ codec: CodecID, _ rate: Int) {
        let format = AudioFormat(codec: codec, sampleRate: rate, channelLayout: .stereo)
        #expect(FFmpegAudioDecoderFactory().passthroughFormat(for: format) == nil)
    }

    struct Bursts: Sendable, CustomTestStringConvertible {
        var fixture: Fixture
        /// Words from one burst to the next.
        var period: Int
        /// Pc's low 7 bits (IEC 61937-2).
        var dataType: UInt16
        /// The payload's first words, the codec's sync word.
        var sync: [UInt16]

        var testDescription: String { fixture.rawValue }
    }

    static let bursts = [
        Bursts(fixture: .ac3Surround, period: 1536 * 2, dataType: 1, sync: [0x0B77]),
        Bursts(fixture: .ac3SurroundTS, period: 1536 * 2, dataType: 1, sync: [0x0B77]),
        Bursts(fixture: .eac3SurroundMKV, period: 6144 * 2, dataType: 21, sync: [0x0B77]),
        Bursts(fixture: .dtsSurroundMKV, period: 512 * 2, dataType: 11, sync: [0x7FFE, 0x8001]),
        Bursts(fixture: .trueHDSurroundMKV, period: 3840 * 8, dataType: 22, sync: []),
    ]

    @Test(arguments: bursts)
    func burstsRepeatAtTheirPeriod(_ expected: Bursts) throws {
        let (fixture, period, dataType, sync) = (expected.fixture, expected.period, expected.dataType, expected.sync)
        let packed = try pack(fixture)
        let words = packed.words
        #expect(words.count.isMultiple(of: period), "\(words.count) words")
        // 2 s of audio; a partial E-AC-3 or TrueHD burst at the end is dropped.
        let bursts = words.count / period
        let expected = 2 * packed.format.sampleRate * packed.format.channelCount / period
        #expect(abs(bursts - expected) <= 1, "\(bursts) bursts, expected ≈ \(expected)")
        for start in stride(from: 0, to: words.count, by: period) {
            guard words[start] == Self.pa, words[start + 1] == Self.pb, words[start + 2] & 0x7F == dataType else {
                Issue.record("No preamble at word \(start): \(words[start..<(start + 4)].map { String($0, radix: 16) })")
                return
            }
            let payload = Array(words[(start + 4)..<(start + 4 + sync.count)])
            #expect(payload == sync, "Payload at word \(start)")
        }
        let first = try #require(packed.timestamps.first)
        #expect(first.frame == 0)
        #expect(abs(first.pts.seconds) < 0.01, "First pts \(first.pts)")
    }

    /// After a flush the next burst starts a new run at the packet after the seek, with its preamble first.
    @Test(arguments: [Fixture.ac3Surround, .eac3SurroundMKV, .trueHDSurroundMKV])
    func flushStartsAtABurst(_ fixture: Fixture) throws {
        let packed = try pack(fixture, seekTo: MediaTime(seconds: 1))
        #expect(packed.words.prefix(2) == [Self.pa, Self.pb])
        let first = try #require(packed.timestamps.first)
        #expect(first.frame == 0)
        #expect(abs(first.pts.seconds - 1) < 0.05, "First pts \(first.pts)")
        #expect(packed.timestamps.count == 1, "One run: bursts are continuous")
    }

    /// Writes that split a frame (never seen from AVIO) still keep every word in its channel.
    @Test func framesSplitAcrossWritesStayAligned() throws {
        let format = AudioFormat(codec: .ac3, sampleRate: 48_000, channelLayout: .unknown(count: 6))
        let output = try #require(FFmpegPassthroughPacker.burstFormat(for: format))
        let sink = CollectingSink(channelCount: 2)
        let packer = try FFmpegPassthroughPacker(format: format, output: output, sink: sink)
        let words = (1...12).map { UInt16($0) }
        let bytes = words.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        for range in [0..<3, 3..<4, 4..<13, 13..<24] {
            _ = bytes[range].withUnsafeBytes { packer.write($0) }
        }
        #expect(sink.samples.map { UInt16(bitPattern: Int16($0 * 32_768)) } == words)
    }

    @Test func otherFormatsAreRefused() throws {
        let format = AudioFormat(codec: .ac3, sampleRate: 48_000, channelLayout: .unknown(count: 6))
        let wrong = PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: .ac3)
        #expect(throws: FFmpegError.self) {
            try FFmpegAudioDecoderFactory().make(format, output: wrong, sink: CollectingSink(channelCount: 2))
        }
    }
}
