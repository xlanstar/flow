/// Big-endian bits of codec headers.
struct BitReader {
    let bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    /// Over the RBSP of an H.264 / HEVC NAL unit payload: emulation prevention bytes (`00 00 03`) removed (H.264 §7.4.1).
    init(rbsp payload: some Collection<UInt8>) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(payload.count)
        var zeros = 0
        for byte in payload {
            if zeros >= 2, byte == 3 {
                zeros = 0
                continue
            }
            zeros = byte == 0 ? zeros + 1 : 0
            bytes.append(byte)
        }
        self.init(bytes)
    }

    mutating func bit() -> Int? {
        read(1)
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

    /// Past the end, later reads return `nil`.
    mutating func skip(_ count: Int) {
        position += count
    }

    /// `ue(v)` (H.264 §9.1).
    mutating func unsignedExpGolomb() -> Int? {
        var leadingZeros = 0
        while true {
            guard let next = bit() else { return nil }
            if next == 1 { break }
            leadingZeros += 1
            guard leadingZeros < 32 else { return nil }
        }
        guard let value = read(leadingZeros) else { return nil }
        return (1 << leadingZeros) - 1 + value
    }

    /// `se(v)` (H.264 §9.1.1).
    mutating func signedExpGolomb() -> Int? {
        unsignedExpGolomb().map { $0 & 1 == 1 ? ($0 + 1) / 2 : -($0 / 2) }
    }

    /// `count` values of `ue(v)` or `se(v)`.
    mutating func skipExpGolomb(_ count: Int) {
        for _ in 0..<count { _ = unsignedExpGolomb() }
    }
}
