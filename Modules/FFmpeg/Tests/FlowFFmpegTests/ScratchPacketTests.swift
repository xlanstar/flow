@testable import FlowFFmpeg
import FlowMedia
import FlowModuleAPI
import Foundation
import libavcodec
import Testing

/// Packets lent without a buffer reference, as text subtitle decoders and the spdif muxer take them: FFmpeg may read
/// `AV_INPUT_BUFFER_PADDING_SIZE` bytes past their end.
struct ScratchPacketTests {
    static let text = Array("First".utf8)

    /// Lends `text`, followed in memory by `following`, as a packet with `padding`.
    func lend(
        padding: Int32,
        following: [UInt8],
        _ body: (_ scratch: AVPacket, _ original: UnsafeRawPointer) throws -> Void
    ) throws {
        let owner = PacketBytes(Data(Self.text + following))
        try owner.bytes.withUnsafeBytes { bytes in
            let original = try #require(bytes.baseAddress)
            let packet = Packet(
                trackIndex: 0, pts: .zero, dts: .zero, duration: nil, isKeyframe: true,
                bytes: UnsafeRawBufferPointer(rebasing: bytes.prefix(Self.text.count)), owner: owner, padding: padding
            )
            try ScratchPacket().send(packet, referenced: false) { try body($0.pointee, original) }
        }
    }

    @Test func unpaddedBytesAreCopiedAndPadded() throws {
        try lend(padding: 0, following: Array(repeating: 0xFF, count: 64)) { scratch, original in
            #expect(scratch.buf != nil)
            let data = try #require(scratch.data)
            #expect(UnsafeRawPointer(data) != original)
            #expect(Int(scratch.size) == Self.text.count)
            #expect(Array(UnsafeBufferPointer(start: data, count: Self.text.count)) == Self.text)
            #expect(UnsafeBufferPointer(start: data + Self.text.count, count: 64).allSatisfy { $0 == 0 })
        }
    }

    @Test func paddedBytesAreLentWithoutACopy() throws {
        try lend(padding: 64, following: Array(repeating: 0, count: 64)) { scratch, original in
            #expect(scratch.buf == nil)
            #expect(UnsafeRawPointer(scratch.data) == original)
            #expect(Int(scratch.size) == Self.text.count)
        }
    }
}
