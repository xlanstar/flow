@testable import FlowFFmpeg
import Testing

/// The shared pieces of the codec header parsers.
struct CodecHeaderTests {
    @Test(arguments: [
        ([0, 0, 1, 0xB3], [3]),
        // A 4-byte start code is a zero byte and a 3-byte one.
        ([0, 0, 0, 1, 0x67, 0, 0, 1, 0x68], [4, 8]),
        ([0, 0, 2, 0, 0, 1], [6]),
        ([1, 0, 0, 1, 1, 0, 0, 1], [4, 8]),
        ([0, 0, 0, 0, 0], []),
        ([0, 1, 0, 0], []),
    ] as [([UInt8], [Int])])
    func startCodesEndAtThePayload(_ bytes: [UInt8], _ offsets: [Int]) {
        #expect(bytes.withUnsafeBytes { Array(StartCodes($0)) } == offsets)
    }

    @Test func rbspDropsEmulationPrevention() {
        let reader = BitReader(rbsp: [0x64, 0, 0, 3, 1, 0, 0, 3, 0, 3])
        #expect(reader.bytes == [0x64, 0, 0, 1, 0, 0, 0, 3])
    }
}
