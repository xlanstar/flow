import Benchmark
@_spi(Benchmark) import FlowFFmpeg
import FlowMedia
import FlowModuleAPI

func audioDecoderBenchmarks() {
    // Audio decode thread per packet: 1024 frames of 16-bit stereo PCM decoded and converted by libswresample to the
    // output's Float32, then written to the sink. PCM keeps the codec's share small, so this is mostly Flow's packet
    // hand-off and the resampler. The packet's owner is not FFmpeg's, so `av_buffer_create` wraps its bytes.
    Benchmark("FFmpegAudioDecoder.decode", configuration: exactAllocationConfiguration(.one)) { benchmark in
        let format = AudioFormat(codec: CodecID("pcm_s16le"), sampleRate: 48_000, channelLayout: .stereo)
        let sink = StubSink()
        let decoder = try FFmpegAudioDecoderFactory().make(format, output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: sink)
        let frames = 1024
        let bytes = PacketBuffer(count: frames * 4 + 64)
        func packet(_ index: Int) -> Packet {
            Packet(
                trackIndex: 0,
                pts: MediaTime(value: Int64(index * frames), timescale: 48_000),
                dts: nil,
                duration: MediaTime(value: Int64(frames), timescale: 48_000),
                isKeyframe: true,
                bytes: UnsafeRawBufferPointer(rebasing: bytes.bytes[0..<(frames * 4)]),
                owner: bytes,
                padding: 64,
                generation: 1
            )
        }
        // The first packet sets up the resampler.
        try decoder.decode(packet(0))
        try benchmark.measure(keeping: decoder, bytes, sink) {
            for index in benchmark.scaledIterations {
                try decoder.decode(packet(index + 1))
            }
        }
    }
}

/// Stands in for the core's `PCMSink` (`PCMBuffer.writeRead` measures the ring).
private final class StubSink: PCMSink, @unchecked Sendable {
    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        blackHole(samples.count)
    }
}
