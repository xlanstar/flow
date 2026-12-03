import Darwin

/// Offsets just past each start code (`00 00 01`) in `bytes`, which delimit the units of MPEG-1/2 and MPEG-4 Part 2
/// headers and of H.264 / HEVC Annex B byte streams. Allocation-free, so the Demux thread may scan packets with it.
struct StartCodes: Sequence, IteratorProtocol {
    private let bytes: UnsafeRawBufferPointer
    /// Where the next start code may begin.
    private var index = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    mutating func next() -> Int? {
        guard let base = bytes.baseAddress else { return nil }
        // memchr is vectorized, and 01 bytes are rare in coded data: each costs a look at the two before it.
        var one = index + 2
        while one < bytes.count, let found = memchr(base + one, 1, bytes.count - one) {
            one = base.distance(to: UnsafeRawPointer(found))
            if bytes[one - 1] == 0, bytes[one - 2] == 0 {
                index = one + 1
                return index
            }
            one += 1
        }
        index = bytes.count
        return nil
    }
}
