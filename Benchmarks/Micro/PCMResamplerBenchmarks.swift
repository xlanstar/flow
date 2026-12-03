import Benchmark
@_spi(Benchmark) import FlowEngine
import Foundation

func pcmResamplerBenchmarks() {
    // Audio render thread per 1024-frame stereo callback while resampling, the ratio changing every callback as drift
    // correction does; the stub source only copies.
    Benchmark("PCMResampler.render", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = PCMResamplerFixture()
        benchmark.measure(keeping: fixture) {
            for index in benchmark.scaledIterations {
                blackHole(fixture.render(ratio: index.isMultiple(of: 2) ? 1.001 : 1.0009))
            }
        }
    }
}

private final class PCMResamplerFixture {
    static let channels = 2
    static let frameCount = 1024
    /// One second at 48 kHz, played in a loop.
    static let sourceFrames = 48_000

    private let resampler = PCMResampler(channelCount: channels)
    private let source: UnsafeMutablePointer<Float>
    private let output: UnsafeMutablePointer<Float>
    private var next = 0

    init() {
        source = .allocate(capacity: Self.sourceFrames * Self.channels)
        for frame in 0..<Self.sourceFrames {
            let value = Float(sin(2 * Double.pi * 997 * Double(frame) / 48_000))
            source[frame * Self.channels] = value
            source[frame * Self.channels + 1] = -value
        }
        output = .allocate(capacity: Self.frameCount * Self.channels)
        output.initialize(repeating: 0, count: Self.frameCount * Self.channels)
        // Enters, so the measured callbacks only resample.
        _ = render(ratio: 1.001)
    }

    deinit {
        source.deallocate()
        output.deallocate()
    }

    func render(ratio: Double) -> PCMResampler.Rendered {
        resampler.render(into: output, frameCount: Self.frameCount, ratio: ratio) { buffer, frames in
            var copied = 0
            while copied < frames {
                let count = min(frames - copied, Self.sourceFrames - next)
                (buffer + copied * Self.channels).update(from: source + next * Self.channels, count: count * Self.channels)
                copied += count
                next = (next + count) % Self.sourceFrames
            }
            return frames
        }
    }
}
