import Benchmark
import FlowMedia
@_spi(Benchmark) import FlowVideoToolbox

func pictureOrderBenchmarks() {
    // Video decode thread per packet: FFmpeg's parser finds the POC that orders VideoToolbox's output (FrameReorder).
    // 64 KB packets, of which only the slice head is copied and parsed. HEVC allocates nothing once the parser's buffers
    // have grown; FFmpeg's H.264 parser allocates a buffer on every call. Thresholds/ holds the exact counts.
    // That allocation and its free cost a few hundred instructions more or less from process to process, as libmalloc's
    // lookup of a pointer's zone and region depends on the heap's layout, so H.264's median process moves up to 9.5%
    // with unchanged code; 1.5× that (docs/benchmark.md#baseline-與-gate).
    for codec in [CodecID.hevc, .h264] {
        let configuration = exactAllocationConfiguration(.one, instructionsPercent: codec == .h264 ? 15 : 2)
        Benchmark("PictureOrder.parse.\(codec)", configuration: configuration) { benchmark in
            let sample = codec == .hevc ? hevc : h264
            let parser = try PictureOrderProbe(VideoFormat(
                codec: codec, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 320, height: 180),
                extradata: sample.configuration
            ))
            let buffer = PacketBuffer(count: 64 * 1024)
            let length = buffer.bytes.count - 4
            buffer.bytes.copyBytes(from: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            UnsafeMutableRawBufferPointer(rebasing: buffer.bytes[4...]).initializeMemory(as: UInt8.self, repeating: 0xFF)
            UnsafeMutableRawBufferPointer(rebasing: buffer.bytes[4..<(4 + sample.slice.count)]).copyBytes(from: sample.slice)
            let packet = UnsafeRawBufferPointer(buffer.bytes)
            guard parser.poc(of: packet) == sample.poc else { fatalError("no POC from the \(codec) packet") }
            benchmark.measure(keeping: parser, buffer) {
                for _ in benchmark.scaledIterations {
                    blackHole(parser.poc(of: packet))
                }
            }
        }
    }
}

private struct Sample {
    let configuration: [UInt8]
    /// The start of a slice NAL unit; the packet fills the rest with 0xFF.
    let slice: [UInt8]
    let poc: Int32
}

/// From scripts/make-fixtures.sh's hevc-bpyramid-pts-dts.mp4: hvcC with VPS, SPS, and PPS, and the slice of the
/// TRAIL_R picture with POC 6.
private let hevc = Sample(
    configuration: [
        0x01, 0x01, 0x60, 0x00, 0x00, 0x00, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xF0, 0x00, 0xFC, 0xFD, 0xF8, 0xF8, 0x00,
        0x00, 0x0F, 0x03, 0xA0, 0x00, 0x01, 0x00, 0x18, 0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00,
        0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0xFF, 0x95, 0x98, 0x09, 0xA1, 0x00, 0x01, 0x00, 0x2E, 0x42, 0x01, 0x01,
        0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0xFF, 0xA0, 0x0A, 0x08, 0x0B, 0x9F,
        0x79, 0x65, 0x66, 0x92, 0x4C, 0xAF, 0x01, 0x6A, 0x02, 0x02, 0x02, 0x08, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00, 0x00, 0x03,
        0x00, 0xF0, 0x40, 0xA2, 0x00, 0x01, 0x00, 0x06, 0x44, 0x01, 0xC1, 0x71, 0xAB, 0x12,
    ],
    slice: [
        0x02, 0x01, 0xD0, 0x31, 0xCB, 0xFD, 0x4F, 0x86, 0x1E, 0x20, 0x2D, 0xB7, 0x24, 0x4B, 0xAC, 0x63, 0x76, 0xFA, 0x2F, 0xB5,
        0x55, 0x4D, 0xC0, 0x11, 0x1C, 0x17, 0x80, 0x51, 0x40, 0x30, 0x5A, 0x20, 0x50,
    ],
    poc: 6
)

/// VTVideoDecoderFactory's warm-up avcC (64×64 Baseline, POC type 2) and a reference P slice: first_mb_in_slice 0,
/// slice_type 5, pps_id 0, frame_num 1, no list modification or memory management operations (POC 2).
private let h264 = Sample(
    configuration: [
        0x01, 0x42, 0xC0, 0x0A, 0xFF, 0xE1, 0x00, 0x17, 0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x26, 0xC0, 0x44, 0x00, 0x00, 0x03,
        0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0x08, 0x3C, 0x48, 0x99, 0x20, 0x01, 0x00, 0x05, 0x68, 0xCB, 0x83, 0xCB, 0x20,
    ],
    slice: [0x41, 0x9A, 0x23],
    poc: 2
)
