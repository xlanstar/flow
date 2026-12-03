@_spi(Testing) @testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowSampling
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// PERF-04: with nothing to do, every engine thread sleeps.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct IdleTests {
    /// CPU time of each engine thread of `session`, by kernel thread id.
    static func cpuTimes(_ session: PlayerSession) throws -> [UInt64: UInt64] {
        let ids = Set(session.engineThreadIDs)
        let usage = try ThreadSampler.sample().filter { ids.contains($0.id) }
        return Dictionary(usage.map { ($0.id, $0.cpuTimeNanoseconds) }, uniquingKeysWith: max)
    }

    /// Engine threads that used more than 20 ms of CPU during 300 ms (a busy loop uses all of it).
    static func busyThreads(_ session: PlayerSession) async throws -> [UInt64: UInt64] {
        let before = try cpuTimes(session)
        try await Task.sleep(for: .milliseconds(300))
        let after = try cpuTimes(session)
        return after.filter { id, time in time - (before[id] ?? 0) > 20_000_000 }
    }

    @Test func threadsSleepAfterEnd() async throws {
        let harness = Harness(media: MockMedia(duration: 0.3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.session.engineThreadIDs.count == 4, "Demux, Video decode, Audio decode, Render")
        // Let in-flight work (final vsync, decoder wakeups) settle.
        try await Task.sleep(for: .milliseconds(100))
        let busy = try await Self.busyThreads(harness.session)
        #expect(busy.isEmpty, "Threads still running after EOF: \(busy)")
        await harness.session.shutdown()
    }

    @Test func threadsSleepWhilePaused() async throws {
        let harness = Harness(media: MockMedia(duration: 3))
        try await harness.start()
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        try await harness.player.execute(.pause)
        try await Task.sleep(for: .milliseconds(100))
        let busy = try await Self.busyThreads(harness.session)
        #expect(busy.isEmpty, "Threads still running while paused: \(busy)")
        await harness.session.shutdown()
    }

    @Test func vsyncStopsWhenVideoEndsBeforeAudio() async throws {
        let harness = Harness(media: MockMedia(duration: 1.5, videoDuration: 0.3))
        try await harness.start()
        let presenter = try #require(harness.presenters.last)
        let lastFrame = MediaTime(value: 8, timescale: 30).nanoseconds
        #expect(await harness.wait { harness.runtime.renders.lastPTS.load(ordering: .relaxed) == lastFrame })
        #expect(await harness.wait { !presenter.active.load(ordering: .acquiring) })
        #expect(harness.session.state == .playing, "Audio still plays")
        #expect(await harness.wait { harness.session.state == .ended })
        await harness.session.shutdown()
    }
}
