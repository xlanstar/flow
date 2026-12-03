import libavcodec
import libavutil

/// NAL unit payloads of an H.264 / HEVC Annex B byte stream (ITU-T H.264 Annex B): the bytes between start codes, less
/// the zero bytes before the next one. Allocation-free.
struct AnnexBUnits: Sequence, IteratorProtocol {
    /// A payload and the bytes before it since the previous payload's end (start code, zero bytes, or anything before
    /// the first start code).
    struct Unit: Equatable {
        var payload: Range<Int>
        var prefix: Int
    }

    private let bytes: UnsafeRawBufferPointer
    private var starts: StartCodes
    private var start: Int?
    private var previousEnd = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
        starts = StartCodes(bytes)
        start = starts.next()
    }

    mutating func next() -> Unit? {
        while let current = start {
            let following = starts.next()
            start = following
            var end = following.map { $0 - 3 } ?? bytes.count
            while end > current, bytes[end - 1] == 0 {
                end -= 1
            }
            guard end > current else { continue }
            defer { previousEnd = end }
            return Unit(payload: current..<end, prefix: current - previousEnd)
        }
        return nil
    }
}

/// NAL unit payloads of 4-byte length-prefixed units (ISO/IEC 14496-15), as `AnnexBConverter` writes them; stops at a
/// length past the end.
struct LengthPrefixedUnits: Sequence, IteratorProtocol {
    private let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    mutating func next() -> Range<Int>? {
        guard offset + 4 <= bytes.count else { return nil }
        let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        let start = offset + 4
        guard length <= bytes.count - start else { return nil }
        offset = start + length
        return start..<offset
    }
}

/// Rewrites Annex B packets (MPEG-TS, AVI) as the 4-byte length-prefixed units the track's avcC / hvcC record implies,
/// on the Demux thread (docs/architecture/modules.md#ffmpeg). Compressed bytes only, never pixels.
///
/// In place when every start code is 3 or 4 bytes and the packet owns its buffer: 4-byte start codes become lengths,
/// and the byte each 3-byte one lacks comes from the buffer's zero padding. Otherwise (zero bytes between units, junk
/// before the first start code, many 3-byte start codes) into a new buffer.
final class AnnexBConverter {
    /// Units of the packet being converted; grows only for a packet with more units than any before.
    private var units: UnsafeMutableBufferPointer<AnnexBUnits.Unit>

    init() {
        units = .allocate(capacity: 64)
    }

    deinit {
        units.deallocate()
    }

    /// Rewrites `packet`, which `av_read_frame` returned refcounted; leaves it as is without a start code.
    /// - Returns: The zero bytes readable after the new data.
    func convert(_ packet: UnsafeMutablePointer<AVPacket>) throws(FFmpegError) -> Int32 {
        let padding = Int32(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let data = packet.pointee.data, let buffer = packet.pointee.buf else { return padding }
        let bytes = UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))
        var count = 0
        var size = 0
        var growth = 0
        var inPlace = av_buffer_is_writable(buffer) != 0
        for unit in AnnexBUnits(bytes) {
            if count == units.count { grow() }
            units[count] = unit
            count += 1
            size += 4 + unit.payload.count
            growth += 4 - unit.prefix
            inPlace = inPlace && (unit.prefix == 3 || unit.prefix == 4)
        }
        guard count > 0 else { return padding }
        let room = buffer.pointee.size - (UnsafeRawPointer(data) - UnsafeRawPointer(buffer.pointee.data.unsafelyUnwrapped))
        if inPlace, growth <= padding, room >= bytes.count + Int(padding) {
            rewriteInPlace(UnsafeMutableRawPointer(data), count: count)
            packet.pointee.size = Int32(size)
            return padding - Int32(growth)
        }
        guard let copy = av_buffer_alloc(size + Int(padding)), let target = copy.pointee.data else { throw .outOfMemory }
        var offset = 0
        for unit in units[0..<count] {
            UnsafeMutableRawPointer(target).storeBytes(of: UInt32(unit.payload.count).bigEndian, toByteOffset: offset, as: UInt32.self)
            (target + offset + 4).update(from: data + unit.payload.lowerBound, count: unit.payload.count)
            offset += 4 + unit.payload.count
        }
        (target + size).initialize(repeating: 0, count: Int(padding))
        av_buffer_unref(&packet.pointee.buf)
        packet.pointee.buf = copy
        packet.pointee.data = target
        packet.pointee.size = Int32(size)
        return padding
    }

    /// Each unit's start code becomes its length, shifting it right by the 3-byte start codes before it. Last unit
    /// first: a unit only moves right, onto bytes of units already moved.
    private func rewriteInPlace(_ data: UnsafeMutableRawPointer, count: Int) {
        var shift = 0
        for unit in units[0..<count] {
            shift += 4 - unit.prefix
        }
        for unit in units[0..<count].reversed() {
            let target = unit.payload.lowerBound + shift
            if shift > 0 { (data + target).copyMemory(from: data + unit.payload.lowerBound, byteCount: unit.payload.count) }
            data.storeBytes(of: UInt32(unit.payload.count).bigEndian, toByteOffset: target - 4, as: UInt32.self)
            shift -= 4 - unit.prefix
        }
    }

    private func grow() {
        let larger = UnsafeMutableBufferPointer<AnnexBUnits.Unit>.allocate(capacity: units.count * 2)
        _ = larger.initialize(fromContentsOf: units)
        units.deallocate()
        units = larger
    }
}
