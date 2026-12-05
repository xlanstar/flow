/// What a LOAS AudioSyncStream frame (MPEG-TS stream type 0x11) says about its length (ISO/IEC 14496-3 §1.7.3): frames
/// carry a StreamMuxConfig now and then and reuse the last one in between.
enum LATMFrame: Equatable {
    /// `useSameStreamMux`: the last StreamMuxConfig's length applies.
    case sameConfig
    /// Its StreamMuxConfig's, in `ADTSTimeline.timescale` units: `numSubFrames` + 1 frames of 1024 or 960 samples at
    /// the core's rate (explicit SBR doubles the decoded rate, not the time).
    case length(Int64)

    /// `nil` if `bytes` is no LOAS frame, or its config is one Flow does not time (AAC-LD and other non-GA object types,
    /// a sampling frequency outside the index table).
    init?(_ bytes: UnsafeRawBufferPointer) {
        var bits = RawBits(bytes)
        guard bits.read(11) == 0x2B7, bits.read(13) != nil, let sameConfig = bits.read(1) else { return nil }
        if sameConfig == 1 {
            self = .sameConfig
            return
        }
        // StreamMuxConfig: audioMuxVersion 1 adds taraBufferFullness and the AudioSpecificConfig's length; version A is
        // reserved.
        guard let version = bits.read(1) else { return nil }
        if version == 1, bits.read(1) != 0 || bits.latmValue() == nil { return nil }
        // allStreamsSameTimeFraming, numSubFrames, numProgram, numLayer; the first layer has its own config.
        guard bits.read(1) != nil, let subFrames = bits.read(6), bits.read(4) != nil, bits.read(3) != nil else { return nil }
        if version == 1, bits.latmValue() == nil { return nil }
        // AudioSpecificConfig: object type, core sampling frequency, channel configuration.
        guard var objectType = bits.objectType(), let rateIndex = bits.read(4), rateIndex < ADTSTimeline.sampleRates.count,
              bits.read(4) != nil else { return nil }
        if objectType == 5 || objectType == 29 {
            // Explicit SBR / PS: the extension's frequency, then the core's object type.
            guard let extensionIndex = bits.read(4), extensionIndex != 0xF || bits.read(24) != nil, let core = bits.objectType() else {
                return nil
            }
            objectType = core
        }
        // GASpecificConfig's frameLengthFlag: 960 samples instead of 1024.
        guard [1, 2, 3, 4, 6, 7, 17, 19, 20, 21, 22].contains(objectType), let shortFrames = bits.read(1) else { return nil }
        let samples = Int64(subFrames + 1) * (shortFrames == 1 ? 960 : 1024)
        self = .length(samples * Int64(ADTSTimeline.timescale) / ADTSTimeline.sampleRates[rateIndex])
    }
}

/// Big-endian bits of a packet's bytes, read in place.
private struct RawBits {
    let bytes: UnsafeRawBufferPointer
    var position = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    /// The next `count` bits as an unsigned value; `nil` past the end.
    mutating func read(_ count: Int) -> Int? {
        guard position + count <= bytes.count * 8 else { return nil }
        var value = 0
        for _ in 0..<count {
            value = value << 1 | Int(bytes[position / 8] >> (7 - UInt8(position % 8)) & 1)
            position += 1
        }
        return value
    }

    /// `LatmGetValue()`: 1 to 4 bytes, as the 2 bits before them say.
    mutating func latmValue() -> Int? {
        guard let extraBytes = read(2) else { return nil }
        var value = 0
        for _ in 0...extraBytes {
            guard let byte = read(8) else { return nil }
            value = value << 8 | byte
        }
        return value
    }

    /// `GetAudioObjectType()`: 5 bits, 31 escaping to 32 + 6 more.
    mutating func objectType() -> Int? {
        guard let type = read(5) else { return nil }
        guard type == 31 else { return type }
        return read(6).map { 32 + $0 }
    }
}
