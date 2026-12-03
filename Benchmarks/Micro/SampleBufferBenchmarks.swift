import Benchmark
import FlowMedia
import FlowModuleAPI
@_spi(Benchmark) import FlowVideoToolbox

func sampleBufferBenchmarks() {
    // Video decode thread per packet: wrapped for VideoToolbox without copying (docs/architecture/engine.md#zero-copy), then
    // released as VideoToolbox does after decoding, which returns the buffer. CoreMedia allocates the block and sample
    // buffers on every call, so Thresholds/ holds the exact count: a change means the wrapping changed, e.g. a copy.
    Benchmark("Packet.sampleBuffer", configuration: exactAllocationConfiguration(.one, instructionsPercent: 7)) { benchmark in
        let probe = try SampleBufferProbe(codec: .hevc, size: PixelSize(width: 3840, height: 2160))
        let buffer = PacketBuffer(count: 64 * 1024)
        let packet = buffer.packet()
        guard let pts = packet.pts else { fatalError("packet without PTS") }
        try benchmark.measure(keeping: buffer, probe) {
            for _ in benchmark.scaledIterations {
                try probe.wrap(packet, pts: pts)
            }
        }
    }
}
