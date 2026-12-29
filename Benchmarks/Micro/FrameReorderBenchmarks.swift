import Benchmark
import CoreVideo
import FlowMedia
import FlowModuleAPI
@_spi(Benchmark) import FlowVideoToolbox

func frameReorderBenchmarks() {
    // VideoToolbox's callback per frame for HEVC 60p with a B-pyramid: output arrives in decode order and leaves in POC
    // order. The Video decode thread announces each packet `lead` packets ahead, as it submits ahead of the callbacks;
    // that ring push is measured too. With the container's PTS; and with PTS = DTS, where every frame looks ahead for
    // an out-of-order PTS and takes its DTS instead (docs/architecture/engine.md#decoding).
    for (name, timestamps) in [("FrameReorder.receive", Timestamps.container), ("FrameReorder.receive.ptsEqualsDTS", .ptsEqualsDTS)] {
        Benchmark(name, configuration: hotPathConfiguration(.kilo)) { benchmark in
            let pixelBuffer = makePixelBuffer()
            let packets = (0..<(benchmark.scaledIterations.count + lead)).map { DecodeOrder($0, timestamps) }
            // Outside the measurement: the stream must come out with increasing PTS, or the benchmark measures the
            // wrong path.
            let check = OrderCheck()
            feed(packets.prefix(64), to: makeReorder(check, image: pixelBuffer))
            guard check.isIncreasing, check.count > 32 else { fatalError("\(name): PTS out of order") }

            let reorder = makeReorder(StubSink(), image: pixelBuffer)
            for packet in packets.prefix(lead) {
                _ = reorder.announce(sequence: packet.sequence, poc: packet.poc, pts: packet.pts, dts: packet.dts)
            }
            benchmark.measure(keeping: reorder, pixelBuffer) {
                for index in benchmark.scaledIterations {
                    let next = packets[index + lead]
                    _ = reorder.announce(sequence: next.sequence, poc: next.poc, pts: next.pts, dts: next.dts)
                    reorder.receive(sequence: packets[index].sequence)
                }
            }
        }
    }
}

/// Packets the decode thread has announced ahead of VideoToolbox's callbacks.
private let lead = 4

/// Callbacks with `image`, 1500 / 90 kHz each.
private func makeReorder(_ sink: any FrameSink, image: CVPixelBuffer) -> FrameReorderProbe {
    let frame = VideoFrame(
        pixelBuffer: image, pts: .zero, duration: MediaTime(value: 1500, timescale: 90_000), color: .bt709, geometry: .identity, generation: 1
    )
    return FrameReorderProbe(sink: sink, frame: frame, reorderDepth: DecodeOrder.reorderDepth)
}

/// As the measured loop does: announce `lead` ahead, then each packet's callback.
private func feed(_ packets: ArraySlice<DecodeOrder>, to reorder: FrameReorderProbe) {
    for (position, packet) in packets.enumerated() {
        _ = reorder.announce(sequence: packet.sequence, poc: packet.poc, pts: packet.pts, dts: packet.dts)
        guard position >= lead else { continue }
        reorder.receive(sequence: packets[packets.startIndex + position - lead].sequence)
    }
}

private enum Timestamps {
    case container
    /// As some muxers write B-frames: PTS in decode order.
    case ptsEqualsDTS
}

/// Packet `index` in decode order: an IDR, then GOPs of 8 as P8 B4 B2 b1 b3 B6 b5 b7 with POC = frame; DTS trails by
/// 3 frames.
private struct DecodeOrder {
    static let pyramid = [8, 4, 2, 1, 3, 6, 5, 7]
    /// b1 follows P8, B4, and B2 in decode order.
    static let reorderDepth = 3

    let sequence: UInt32
    let poc: Int32
    let pts: MediaTime
    let dts: MediaTime

    init(_ index: Int, _ timestamps: Timestamps) {
        let frame = index == 0 ? 0 : (index - 1) / 8 * 8 + Self.pyramid[(index - 1) % 8]
        sequence = UInt32(index) & FrameReorderProbe.sequenceMask
        poc = Int32(frame)
        dts = MediaTime(value: Int64(index - 3) * 1500, timescale: 90_000)
        pts = timestamps == .container ? MediaTime(value: Int64(frame) * 1500, timescale: 90_000) : dts
    }
}

private final class StubSink: FrameSink {
    func push(_ frame: VideoFrame) {
        blackHole(frame.pts)
    }

    func framesInFlightDidDecrease() {}
}

/// Records whether pushed PTS only increase. Used from one thread at a time, as `FrameReorder` pushes.
private final class OrderCheck: FrameSink, @unchecked Sendable {
    private(set) var count = 0
    private(set) var isIncreasing = true
    private var last: MediaTime?

    func push(_ frame: VideoFrame) {
        if let last, frame.pts <= last { isIncreasing = false }
        last = frame.pts
        count += 1
    }

    func framesInFlightDidDecrease() {}
}
