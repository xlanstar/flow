@_spi(Testing) @testable import FlowEngine
import FlowTestSupport
import Testing

/// `PlaybackMonitor` on a virtual host clock, so each poll happens only when the test advances it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PlaybackMonitorTests {
    /// The Render thread may take a forward frame step before the monitor polls: nothing waits by the first poll, which
    /// still comes, so the position after the step is published; then polling stops.
    @Test func frameStepTakenBeforeTheFirstPollIsPublished() async throws {
        let harness = Harness(media: MockMedia(duration: 1))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 })
        let pipeline = try #require(harness.session.pipeline)
        let clock = ManualHostClock()
        let monitor = PlaybackMonitor(configuration: EngineConfiguration(), hostClock: clock)
        monitor.subject = { PlaybackMonitor.Subject(pipeline: pipeline, machine: PlaybackStateMachine(.ready), displaying: true) }
        var polls = 0
        monitor.observe { _ in polls += 1 }

        monitor.frameStepRequested()
        try #require(await harness.wait { clock.sleeperCount == 1 }, "A poll is scheduled")
        clock.advance(milliseconds: 10)
        #expect(await harness.wait { polls == 1 })
        // A poll schedules the next one before it returns.
        #expect(clock.sleeperCount == 0, "No poll after it")
        await harness.session.shutdown()
    }
}
