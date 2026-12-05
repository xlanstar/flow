import CoreVideo
import Darwin
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// AV1 clips from `scripts/make-fixtures.sh` in IVF, which these tests read themselves: modules do not depend on each
/// other, so no demuxer.
enum Clip: String, CaseIterable, CustomTestStringConvertible {
    case main = "av1.ivf"
    case tenBitHDR10 = "av1-10bit-hdr10.ivf"
    case grain = "av1-grain.ivf"
    case yuv444 = "av1-yuv444.ivf"
    case tenBitYUV422 = "av1-10bit-yuv422.ivf"
    case gray = "av1-gray.ivf"
    case gbr = "av1-gbr.ivf"
    case twelveBit = "av1-12bit.ivf"
    case tenBitGray = "av1-10bit-gray.ivf"

    var testDescription: String { rawValue }

    /// What a demuxer would report from the sequence header.
    var format: VideoFormat {
        if self == .gbr {
            // BT.709 primaries, sRGB transfer, and the identity matrix: full range, no chroma format.
            return VideoFormat(
                codec: .av1, profile: 1, bitDepth: 8, chromaFormat: nil, chromaBitDepth: nil, size: PixelSize(width: 320, height: 180),
                color: ColorInfo(primaries: .bt709, transfer: .srgb, matrix: .identity, range: .full), frameRate: FrameRate(30)
            )
        }
        let (depth, chroma): (Int, ChromaFormat) = switch self {
        case .main, .grain: (8, .yuv420)
        case .tenBitHDR10: (10, .yuv420)
        case .yuv444: (8, .yuv444)
        case .tenBitYUV422: (10, .yuv422)
        case .gray: (8, .monochrome)
        case .gbr: (8, .yuv444)
        case .twelveBit: (12, .yuv420)
        case .tenBitGray: (10, .monochrome)
        }
        return VideoFormat(
            codec: .av1, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: chroma == .monochrome ? nil : depth,
            size: PixelSize(width: 320, height: 180), color: ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709),
            frameRate: FrameRate(30)
        )
    }

    /// Temporal units in file order, keyframes every 15.
    func packets(generation: UInt32 = 1) throws -> [Packet] {
        try IVFFile(Fixtures.data(rawValue)).packets(generation: generation)
    }
}

/// An IVF file: a 32-byte header (`DKIF`, fourcc, size, time base), then per frame a 12-byte header (size, timestamp)
/// and its bytes.
struct IVFFile {
    let timeBase: (numerator: Int64, denominator: Int64)
    let frames: [(timestamp: Int64, bytes: Data)]

    init(_ data: Data) throws {
        func value<T: FixedWidthInteger>(_ offset: Int, as _: T.Type) -> T {
            data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
        }
        guard data.count >= 32, data.prefix(4) == Data("DKIF".utf8) else { throw IVFError() }
        timeBase = (Int64(value(20, as: UInt32.self)), Int64(value(16, as: UInt32.self)))
        var frames: [(Int64, Data)] = []
        var offset = Int(value(6, as: UInt16.self))
        while offset + 12 <= data.count {
            let size = Int(value(offset, as: UInt32.self))
            let timestamp = Int64(value(offset + 4, as: UInt64.self))
            guard offset + 12 + size <= data.count else { throw IVFError() }
            frames.append((timestamp, data.subdata(in: (offset + 12)..<(offset + 12 + size))))
            offset += 12 + size
        }
        self.frames = frames
    }

    func packets(generation: UInt32) -> [Packet] {
        frames.enumerated().map { index, frame in
            let owner = PacketBytes(frame.bytes)
            let pts = MediaTime(value: frame.timestamp * timeBase.numerator, timescale: Int32(timeBase.denominator))
            var packet = Packet(
                trackIndex: 0, pts: pts, dts: pts, duration: nil, isKeyframe: index % 15 == 0, bytes: UnsafeRawBufferPointer(owner.bytes),
                owner: owner
            )
            packet.generation = generation
            return packet
        }
    }
}

struct IVFError: Error {}

/// `Packet.owner` for a copy of the bytes.
// @unchecked: the bytes are written once, in init.
final class PacketBytes: @unchecked Sendable {
    let bytes: UnsafeMutableRawBufferPointer

    init(_ data: Data) {
        bytes = .allocate(byteCount: data.count, alignment: 16)
        bytes.copyBytes(from: data)
    }

    deinit {
        bytes.deallocate()
    }
}

/// Records pushed frames; keeps the buffers of the first `buffersKept` only, so decoding never runs out of them.
final class RecordingFrameSink: FrameSink {
    // @unchecked: the buffer is only read after decoding.
    struct Frame: @unchecked Sendable {
        var pts: MediaTime
        var generation: UInt32
        var color: ColorInfo
        var pixelFormat: OSType
        var size: PixelSize
        var hasSurface: Bool
        var buffer: CVPixelBuffer?
    }

    let buffersKept: Int
    let frames = Mutex<[Frame]>([])

    init(buffersKept: Int = 1) {
        self.buffersKept = buffersKept
    }

    func push(_ frame: VideoFrame) {
        let buffer = frame.pixelBuffer
        frames.withLock { frames in
            frames.append(Frame(
                pts: frame.pts, generation: frame.generation, color: frame.color, pixelFormat: CVPixelBufferGetPixelFormatType(buffer),
                size: PixelSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
                hasSurface: CVPixelBufferGetIOSurface(buffer) != nil, buffer: frames.count < buffersKept ? buffer : nil
            ))
        }
    }

    func framesInFlightDidDecrease() {}

    var snapshot: [Frame] { frames.withLock { $0 } }
}

/// Base scheduling priority of each thread of the process named `name`.
func threadPriorities(named name: String) -> [Int32] {
    var list: thread_act_array_t?
    var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
    defer {
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
    }
    return (0..<Int(count)).compactMap { index in
        var info = thread_extended_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(list[index], thread_flavor_t(THREAD_EXTENDED_INFO), $0, &size) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let threadName = withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return threadName == name ? info.pth_priority : nil
    }
}
