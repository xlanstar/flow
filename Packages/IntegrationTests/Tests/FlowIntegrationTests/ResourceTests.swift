@_spi(Testing) import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowSampling
import Foundation
import Testing

/// PERF-04 and docs/architecture/engine.md#時鐘與-av-同步 with the real media modules.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ResourceTests {
    /// CPU time of each engine thread, by kernel thread id.
    func cpuTimes(_ session: PlayerSession) throws -> [UInt64: UInt64] {
        let ids = Set(session.engineThreadIDs)
        let usage = try ThreadSampler.sample().filter { ids.contains($0.id) }
        return Dictionary(usage.map { ($0.id, $0.cpuTimeNanoseconds) }, uniquingKeysWith: max)
    }

    @Test func engineThreadsSleepAfterEnd() async throws {
        let harness = Harness()
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.engineThreadIDs.count == 4, "Demux, Video decode, Audio decode, Render")
        try await Task.sleep(for: .milliseconds(100))
        let before = try cpuTimes(harness.session)
        try await Task.sleep(for: .milliseconds(500))
        let after = try cpuTimes(harness.session)
        // A busy loop uses all 500 ms.
        let busy = after.filter { id, time in time - (before[id] ?? 0) > 20_000_000 }
        #expect(busy.isEmpty, "Threads still running after EOF: \(busy)")
        await harness.session.shutdown()
    }

    @Test func resumeContinuesFromThePausedPosition() async throws {
        let harness = Harness()
        try await harness.load("h264-aac.mp4")
        let session = harness.session
        #expect(await harness.wait { session.state == .playing && session.position.seconds > 0.3 })
        try await harness.player.execute(.pause)
        let pausedAt = session.position.seconds
        try await Task.sleep(for: .milliseconds(300))

        let resumedAt = session.hostClock.now()
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.position.seconds > pausedAt + 0.2 })
        let elapsed = Double(session.hostClock.now().nanoseconds(since: resumedAt)) / 1e9
        let jump = session.position.seconds - pausedAt - elapsed
        #expect(abs(jump) < 0.05, "Position jumped \(jump) s on resume")
        await session.shutdown()
    }
}
