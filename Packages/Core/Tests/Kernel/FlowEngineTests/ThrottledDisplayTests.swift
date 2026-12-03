import FlowController
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// A throttled display link (occluded window: vsync every 2 s) must not delay EOF or seek completion.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ThrottledDisplayTests {
    static let throttled = 2.0

    @Test func endOfFileFollowsTheClock() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5), vsyncInterval: Self.throttled)
        try await harness.start()
        let started = ContinuousClock.now
        #expect(await harness.wait(timeout: 1.5) { harness.session.state == .ended })
        #expect(ContinuousClock.now - started < .seconds(1.5), "EOF waited for the display link")
        #expect(harness.events.last == .endFile(.endOfFile))
        await harness.session.shutdown()
    }

    @Test func videoOnlyEndOfFileFollowsTheClock() async throws {
        let harness = Harness(media: MockMedia(duration: 0.5, hasAudio: false), vsyncInterval: Self.throttled)
        try await harness.start()
        #expect(await harness.wait(timeout: 1.5) { harness.session.state == .ended })
        await harness.session.shutdown()
    }

    /// On a virtual host clock: the display wait limit passes in host time, not in real time.
    @Test func pausedSeekCompletesWithoutVSync() async throws {
        let harness = Harness(vsyncInterval: Self.throttled, hostClock: ManualHostClock())
        try await harness.start(paused: true)
        // The load completes without a vsync too; by then its frames fill the queue up to the high water.
        #expect(await harness.advance { harness.events.contains(.playbackRestart) })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.4), mode: .keyframe))
        #expect(harness.session.state == .seeking)
        #expect(await harness.advance { harness.session.state == .ready })
        // Keyframe seek lands on frame 10; the position follows it even before it is drawn.
        #expect(harness.player.value(of: .playbackPosition).nanoseconds == MediaTime(value: 10, timescale: 30).nanoseconds)
        #expect(harness.events.last == .playbackRestart)
        await harness.session.shutdown()
    }

    @Test func playingSeekCompletesWithoutVSync() async throws {
        let harness = Harness(media: MockMedia(duration: 3), vsyncInterval: Self.throttled)
        try await harness.start()
        #expect(await harness.wait(timeout: 1) { harness.session.state == .playing })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.wait(timeout: 1) { harness.session.state == .playing })
        await harness.session.shutdown()
    }
}
