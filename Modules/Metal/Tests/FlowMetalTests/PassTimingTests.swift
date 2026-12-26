@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

extension Metal4Tests {
    /// `DisplayPassTimer` and `DisplayConnection.passTimes(for:)` (docs/architecture/rendering.md#displayruntime).
    @Suite("GPU time of each pass")
    struct PassTimingTests {
        /// A frame of `buffer` shown for `duration` nanoseconds.
        static func frame(_ buffer: CVPixelBuffer, pts: Int64, duration: Int64 = 41_666_667) -> VideoFrame {
            VideoFrame(
                pixelBuffer: buffer,
                pts: MediaTime(value: pts, timescale: 1_000_000_000),
                duration: MediaTime(value: duration, timescale: 1_000_000_000),
                color: SubmissionTests.color,
                geometry: .identity,
                generation: 1
            )
        }

        /// Renders `frames` one at a time, each after the GPU and the handler of the one before finished, with
        /// `duration` per frame and as the refresh interval.
        static func render(_ harness: Harness, _ buffer: CVPixelBuffer, frames: Range<Int>, duration: Int64 = 41_666_667) async throws {
            let timing = VSyncTiming(targetTime: HostTime(nanoseconds: 0), presentationTime: HostTime(nanoseconds: 0), interval: duration)
            for index in frames {
                harness.pipeline.render(frame(buffer, pts: Int64(index), duration: duration), overlay: nil, for: timing)
                harness.submitter.waitUntilIdle()
                // Feedback handlers run on a Metal thread shortly after the event signals.
                for _ in 0..<200 where harness.pipeline.passTimer?.isTiming == true {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
        }

        @Test("A plan with nodes times each pass while the statistics are read; a plan without times none")
        func timesPassesWhileRead() async throws {
            let plan = MultiPassPlans.main(SubmissionTests.plan(), nodes: 1)
            let harness = try Harness(plan, nodes: [InvertNode(id: "invert", hook: .main, context: requireContext())])
            let buffer = try SubmissionTests.buffers(1)[0]
            _ = harness.connection.statistics
            try await Self.render(harness, buffer, frames: 0..<DisplayPassTime.recentFrames)

            let times = harness.connection.passTimes(for: plan)
            #expect(times.count == 3)
            #expect(times.allSatisfy { $0.frames == UInt64(DisplayPassTime.recentFrames) }, "\(times)")
            #expect(times.allSatisfy { $0.time > 0 && $0.recentMinimum > 0 && $0.recentMinimum <= $0.time }, "\(times)")
            #expect(harness.connection.passTimes(for: SubmissionTests.plan()).isEmpty, "Another plan's")

            let plain = try Harness(SubmissionTests.plan())
            #expect(plain.pipeline.passTimer == nil)
            _ = plain.connection.statistics
            plain.renderAndWait(makeFrame(buffer, color: SubmissionTests.color))
            #expect(plain.connection.passTimes(for: SubmissionTests.plan()).isEmpty)
        }

        @Test("Unread, the first frame and one in 16 are timed; every frame while they run longer than they show, at most 8 in a row")
        func samplesUntilOverrunning() async throws {
            let plan = MultiPassPlans.main(SubmissionTests.plan(), nodes: 1)
            let harness = try Harness(plan, nodes: [InvertNode(id: "invert", hook: .main, context: requireContext())])
            let buffer = try SubmissionTests.buffers(1)[0]
            let frames = { harness.connection.passTimes(for: plan).first?.frames ?? 0 }
            // Event values 1...32: the first, 16, and 32.
            try await Self.render(harness, buffer, frames: 0..<32)
            #expect(frames() == 3)
            #expect(harness.connection.passTimes(for: plan).allSatisfy { $0.recentMinimum == 0 }, "Fewer than recentFrames")

            // 33...48 shown for 1 ns: 48 is timed, runs past it, and so do the frames after it.
            try await Self.render(harness, buffer, frames: 32..<51, duration: 1)
            #expect(frames() == 7)
            // 52 is timed and within its time: back to one in 16.
            try await Self.render(harness, buffer, frames: 51..<60)
            #expect(frames() == 8)
            // 64 runs past it and so do the 7 after it; after 8 in a row, one in 16 again: 80.
            try await Self.render(harness, buffer, frames: 60..<80, duration: 1)
            #expect(frames() == 17)
        }

        @Test("Passes each within the frame's time but not together have every frame timed, from the first of a pipeline")
        func timesPassesTogether() async throws {
            let plan = MultiPassPlans.main(SubmissionTests.plan(), nodes: 2)
            let nodes = try (0..<2).map { try InvertNode(id: "invert\($0)", hook: .main, context: requireContext()) }
            let harness = try Harness(plan, nodes: nodes)
            let timer = try #require(harness.pipeline.passTimer)
            let buffer = try SubmissionTests.buffers(1)[0]
            // So long that no frame runs past it, then between the longest pass and all of them.
            _ = harness.connection.statistics
            try await Self.render(harness, buffer, frames: 0..<4)
            let passes = timer.times.map { $0.time / $0.frames }
            let (longest, total) = (passes.max() ?? 0, passes.reduce(0, +))
            try #require(longest < total)

            let again = try Harness(plan, nodes: nodes)
            let limit = Int64(longest + (total - longest) / 8)
            try await Self.render(again, buffer, frames: 0..<8, duration: limit)
            #expect(again.connection.passTimes(for: plan).first?.frames ?? 0 >= 6, "\(passes) over \(limit)")
        }
    }
}
