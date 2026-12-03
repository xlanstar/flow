@testable import FlowFFmpeg
import libavcodec
import libavutil
import Testing

/// Start code to length prefix rewriting (docs/architecture/modules.md#ffmpeg).
struct AnnexBTests {
    /// A refcounted packet holding `bytes`, as `av_read_frame` returns it.
    func packet(_ bytes: [UInt8]) throws -> UnsafeMutablePointer<AVPacket> {
        let packet = try #require(av_packet_alloc())
        #expect(av_new_packet(packet, Int32(bytes.count)) == 0)
        packet.pointee.data.update(from: bytes, count: bytes.count)
        return packet
    }

    func contents(_ packet: UnsafeMutablePointer<AVPacket>) -> [UInt8] {
        Array(UnsafeBufferPointer(start: packet.pointee.data, count: Int(packet.pointee.size)))
    }

    /// Units after 3- and 4-byte start codes, without the zero bytes before the next one or anything before the first.
    @Test func unitsBetweenStartCodes() {
        let bytes: [UInt8] = [9, 9, 0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 0, 1, 0x65, 0, 4, 0, 0]
        let units = bytes.withUnsafeBytes { Array(AnnexBUnits($0)) }
        #expect(units == [
            AnnexBUnits.Unit(payload: 6..<9, prefix: 6),
            AnnexBUnits.Unit(payload: 12..<14, prefix: 3),
            AnnexBUnits.Unit(payload: 19..<22, prefix: 5),
        ])
        #expect([UInt8]().withUnsafeBytes { Array(AnnexBUnits($0)) }.isEmpty)
    }

    @Test func lengthPrefixedUnitsStopAtATruncatedLength() {
        let bytes: [UInt8] = [0, 0, 0, 2, 0x67, 1, 0, 0, 0, 9, 0x68]
        #expect(bytes.withUnsafeBytes { Array(LengthPrefixedUnits($0)) } == [4..<6])
    }

    /// 4-byte start codes become lengths where they are; 3-byte ones shift later units into the padding.
    @Test func rewritesInPlace() throws {
        var packet: UnsafeMutablePointer<AVPacket>? = try packet([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 4])
        defer { av_packet_free(&packet) }
        let converted = try #require(packet)
        let data = converted.pointee.data
        let padding = try AnnexBConverter().convert(converted)
        #expect(converted.pointee.data == data, "No copy")
        #expect(contents(converted) == [0, 0, 0, 3, 0x67, 1, 2, 0, 0, 0, 2, 0x68, 3, 0, 0, 0, 2, 0x65, 4])
        #expect(padding == Int32(AV_INPUT_BUFFER_PADDING_SIZE) - 1)
        #expect(try UnsafeBufferPointer(start: #require(data) + 19, count: Int(padding)).allSatisfy { $0 == 0 })
    }

    /// Bytes before the first start code, or zero bytes between units: into a new buffer.
    @Test(arguments: [
        ([9, 9, 0, 0, 1, 0x67, 1], [0, 0, 0, 2, 0x67, 1]),
        ([0, 0, 1, 0x67, 1, 0, 0, 0, 0, 1, 0x68], [0, 0, 0, 2, 0x67, 1, 0, 0, 0, 1, 0x68]),
    ] as [([UInt8], [UInt8])])
    func copies(_ input: [UInt8], _ output: [UInt8]) throws {
        var packet: UnsafeMutablePointer<AVPacket>? = try packet(input)
        defer { av_packet_free(&packet) }
        let converted = try #require(packet)
        let data = converted.pointee.data
        #expect(try AnnexBConverter().convert(converted) == Int32(AV_INPUT_BUFFER_PADDING_SIZE))
        #expect(converted.pointee.data != data)
        #expect(contents(converted) == output)
    }

    /// Another reference to the buffer (a packet still queued) keeps its bytes.
    @Test func sharedBufferCopies() throws {
        let input: [UInt8] = [0, 0, 0, 1, 0x67, 1]
        var packet: UnsafeMutablePointer<AVPacket>? = try packet(input)
        var reference = av_buffer_ref(packet?.pointee.buf)
        defer {
            av_packet_free(&packet)
            av_buffer_unref(&reference)
        }
        let converted = try #require(packet)
        _ = try AnnexBConverter().convert(converted)
        #expect(contents(converted) == [0, 0, 0, 2, 0x67, 1])
        #expect(try Array(UnsafeBufferPointer(start: #require(reference).pointee.data, count: input.count)) == input)
    }

    /// More 3-byte start codes than the padding absorbs; the unit list grows past its first capacity.
    @Test func manyShortStartCodesCopy() throws {
        let units = 100
        var packet: UnsafeMutablePointer<AVPacket>? = try packet(Array(repeating: [0, 0, 1, 0x41], count: units).flatMap(\.self))
        defer { av_packet_free(&packet) }
        let converted = try #require(packet)
        #expect(try AnnexBConverter().convert(converted) == Int32(AV_INPUT_BUFFER_PADDING_SIZE))
        #expect(contents(converted) == Array(repeating: [0, 0, 0, 1, 0x41], count: units).flatMap(\.self))
    }

    @Test func leavesPacketsWithoutStartCodes() throws {
        var packet: UnsafeMutablePointer<AVPacket>? = try packet([0, 0, 0, 2, 0x67, 1])
        defer { av_packet_free(&packet) }
        let converted = try #require(packet)
        let data = converted.pointee.data
        _ = try AnnexBConverter().convert(converted)
        #expect(converted.pointee.data == data && contents(converted) == [0, 0, 0, 2, 0x67, 1])
    }
}
