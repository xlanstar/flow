@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import Testing

/// LOAS / LATM AAC in MPEG-TS (stream type 0x11): frame lengths from the StreamMuxConfig (ISO/IEC 14496-3 §1.7.3).
struct LATMTests {
    /// A LOAS frame from `bits` after the sync word and length, padded to whole bytes.
    static func frame(_ bits: String) -> [UInt8] {
        let all = "01010110111" + "0000000000100" + bits.filter { $0 != " " }
        let padded = all + String(repeating: "0", count: (8 - all.count % 8) % 8)
        return stride(from: 0, to: padded.count, by: 8).map { start in
            let slice = padded.dropFirst(start).prefix(8)
            return UInt8(slice, radix: 2) ?? 0
        }
    }

    static func length(_ samples: Int64, rate: Int64) -> LATMFrame {
        .length(samples * Int64(ADTSTimeline.timescale) / rate)
    }

    @Test(arguments: [
        // useSameStreamMux.
        ("1", LATMFrame?.some(.sameConfig)),
        // Version 0, one subframe; AAC LC, 48 kHz, stereo, 1024 samples (FFmpeg's LATM muxer).
        ("0 0 1 000000 0000 000 00010 0011 0010 0", length(1024, rate: 48_000)),
        // frameLengthFlag: 960 samples; two subframes.
        ("0 0 1 000001 0000 000 00010 0011 0010 1", length(2 * 960, rate: 48_000)),
        // Version 1: taraBufferFullness and the config's length (one byte each), 44.1 kHz.
        ("0 1 0 00 11111111 1 000000 0000 000 00 00010000 00010 0100 0010 0", length(1024, rate: 44_100)),
        // Explicit SBR: the core's 24 kHz times the frames, not the extension's 48 kHz.
        ("0 0 1 000000 0000 000 00101 0110 0010 0011 00010 0", length(1024, rate: 24_000)),
        // AAC-LD frames are 480 or 512 samples: not timed.
        ("0 0 1 000000 0000 000 10111 0011 0010 0", nil),
        // A frequency outside the table.
        ("0 0 1 000000 0000 000 00010 1111", nil),
    ])
    func frameLength(_ bits: String, _ expected: LATMFrame?) {
        Self.frame(bits).withUnsafeBytes { #expect(LATMFrame($0) == expected) }
    }

    @Test func notLOAS() {
        [0xFF, 0xF1, 0x4C, 0x80, 0x10, 0x1F, 0xFC].withUnsafeBytes { #expect(LATMFrame($0) == nil, "ADTS") }
        [0x56].withUnsafeBytes { #expect(LATMFrame($0) == nil, "Cut short") }
    }

    /// Frames reusing the config take its length; a seek forgets where the last ended, not the config.
    @Test func continuationRemembersTheConfig() {
        var continuation = AACContinuation(.latm)
        let config = Self.frame("0 0 1 000000 0000 000 00010 0011 0010 0")
        let same = Self.frame("1")
        let start = MediaTime(value: 90_000, timescale: 90_000)
        let length = MediaTime(value: 1024, timescale: 48_000)
        same.withUnsafeBytes { #expect(continuation.place($0, pts: start) == nil, "No config yet") }
        config.withUnsafeBytes { #expect(continuation.place($0, pts: start)?.pts == start) }
        same.withUnsafeBytes { #expect(continuation.place($0, pts: nil)?.pts == start + length) }
        continuation.reset()
        same.withUnsafeBytes {
            let placed = continuation.place($0, pts: nil)
            #expect(placed?.pts == nil && placed?.duration == length)
        }
    }
}
