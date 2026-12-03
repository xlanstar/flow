import Benchmark
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Synchronization

/// An IOSurface-backed, Metal-compatible buffer like decoder output (the `VideoFrame` contract); 64 × 64 NV12 by default.
func makePixelBuffer(width: Int = 64, height: Int = 64, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) -> CVPixelBuffer {
    let attributes = [
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
    ] as CFDictionary
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, format, attributes, &pixelBuffer)
    guard status == kCVReturnSuccess, let pixelBuffer else { fatalError("CVPixelBufferCreate failed: \(status)") }
    return pixelBuffer
}

/// Frame `index` of a stream at `rate` frames per `seconds` seconds, e.g. 24000/1001 for 23.976p.
func makeFrame(_ pixelBuffer: CVPixelBuffer, index: Int, rate: Int32, seconds: Int64 = 1, generation: UInt32 = 1) -> VideoFrame {
    VideoFrame(
        pixelBuffer: pixelBuffer,
        pts: MediaTime(value: Int64(index) * seconds, timescale: rate),
        duration: MediaTime(value: seconds, timescale: rate),
        color: .bt709,
        geometry: .identity,
        generation: generation
    )
}

/// Packet bytes and their owner, standing in for the demuxer's refcounted buffer (`FFmpegBuffer`).
// @unchecked: `bytes` are written only in `init` and freed in `deinit`.
final class PacketBuffer: @unchecked Sendable {
    let bytes: UnsafeMutableRawBufferPointer

    init(count: Int) {
        bytes = .allocate(byteCount: count, alignment: 16)
        bytes.initializeMemory(as: UInt8.self, repeating: 0)
    }

    deinit {
        bytes.deallocate()
    }

    /// A packet of a 60p stream at 90 kHz over these bytes.
    func packet() -> Packet {
        Packet(
            trackIndex: 0,
            pts: MediaTime(value: 3000, timescale: 90_000),
            dts: MediaTime(value: 1500, timescale: 90_000),
            duration: MediaTime(value: 1500, timescale: 90_000),
            isKeyframe: false,
            bytes: UnsafeRawBufferPointer(bytes),
            owner: self,
            generation: 1
        )
    }
}

/// Host clock the benchmark advances, so timestamps follow the simulated stream instead of the wall clock.
final class ManualHostClock: HostClock {
    private let nanoseconds = Atomic<UInt64>(0)

    func now() -> HostTime {
        HostTime(nanoseconds: nanoseconds.load(ordering: .relaxed))
    }

    func set(_ time: HostTime) {
        nanoseconds.store(time.nanoseconds, ordering: .relaxed)
    }

    /// Benchmarks only read it.
    func sleep(until deadline: HostTime) async throws {
        preconditionFailure("ManualHostClock does not sleep")
    }
}

extension Benchmark {
    /// Measures only `body`. Swift may release an object right after its last use, inside `body`, which would measure
    /// its teardown (releasing an IOSurface-backed `CVPixelBuffer` allocates); `fixtures` live until measuring stops.
    func measure(keeping fixtures: Any..., body: () throws -> Void) rethrows {
        try withExtendedLifetime(fixtures) {
            startMeasurement()
            try body()
            stopMeasurement()
        }
    }
}
