@_spi(Testing) @testable import FlowEngine
import FlowController
import FlowMedia
import FlowPlayerAPI
import FlowTestSupport
import Testing

/// A paused seek pauses before its hold (`PlayerSession.pauseBeforeSeek`): the first frame's hold
/// (`SyncController.videoQueued`) does not try again, so a clock write after the seek's hold would leave the clock at the
/// target instead of the frame.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PausedSeekTests {
    enum Command: CaseIterable, Sendable {
        case seek
        case frameStepBack
    }

    @Test(arguments: Command.allCases)
    func writesNoClockAfterTheHold(_ command: Command) async throws {
        // Closed while the seek runs: the new generation's first frame, and its hold, wait for it. Loading at the start
        // does not seek.
        let gate = MockGate()
        let media = MockMedia()
        let harness = Harness(media: media, demuxer: MockDemuxerFactory(media: media, seekGate: gate))
        try await harness.start(paused: true)
        try #require(await harness.wait { harness.restarts == 1 && harness.shownIndex == 0 })
        let landing: Int64
        switch command {
        case .seek:
            try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.4), mode: .keyframe))
            landing = 10
        case .frameStepBack:
            // Forward steps take queued frames without a seek.
            for index in Int64(1)...2 {
                try await harness.player.execute(.frameStep, .forward)
                try #require(await harness.wait { harness.shownIndex == index })
            }
            try await harness.player.execute(.frameStep, .backward)
            landing = 1
        }
        let pipeline = harness.session.pipeline
        #expect(pipeline?.seekHoldVersion != nil)
        #expect(pipeline?.clockVersion == pipeline?.seekHoldVersion, "No clock write after a paused seek's hold")
        // Before any `#require`: a closed gate keeps the Demux thread, and so `shutdown`, waiting.
        gate.open()

        #expect(await harness.wait { harness.restarts == 2 && harness.positionIndex == landing }, harness.waitContext)
        await harness.session.shutdown()
    }
}
