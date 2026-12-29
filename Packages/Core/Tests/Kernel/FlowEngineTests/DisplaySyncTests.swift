@_spi(Benchmark) @testable import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

// docs/architecture/engine.md#clock-and-av-sync: display-resample on a simulated display (`DisplaySyncHarness`), with audio
// from a simulated 48 kHz device running 50 ppm fast where noted.

/// Each frame shows exactly its refreshes, from the cadence, not from the callbacks.
@Suite(.timeLimit(.minutes(2)))
struct DisplaySyncCadenceTests {
    /// 5 refreshes for 24p on 120 Hz at 24 or 120 Hz callbacks, 1 for 119.88p on 120 Hz, 3 and 2 in turn for 23.976p on
    /// 60 Hz.
    @Test(arguments: [
        (FrameRate(24), 120.0, Int64(1), [Int64(5)]),
        (FrameRate(24), 120.0, Int64(5), [Int64(5)]),
        (FrameRate(24_000, 1001), 120.0, Int64(5), [Int64(5)]),
        (FrameRate(120_000, 1001), 120.0, Int64(1), [Int64(1)]),
        (FrameRate(24_000, 1001), 60.0, Int64(1), [Int64(3), Int64(2)]),
        (FrameRate(30_000, 1001), 60.0, Int64(2), [Int64(2)]),
        (FrameRate(30_000, 1001), 120.0, Int64(4), [Int64(4)]),
    ])
    func framesShowTheirRefreshesExactly(frameRate: FrameRate, refreshRate: Double, callbackSlots: Int64, pattern: [Int64]) throws {
        let harness = try DisplaySyncHarness(frameRate: frameRate, refreshRate: refreshRate, callbackSlots: callbackSlots)
        #expect(harness.runUntilLocked())
        // Only drops once locked: a start that is late shows the first frame, then catches up by dropping one.
        let droppedBeforeLock = harness.statistics.framesDropped
        let locked = try #require(harness.lockedSlot)
        harness.run(for: 30)
        #expect(harness.unlockedVsyncs == 0)
        try Self.expectCadence(harness.spans(from: locked).dropFirst().map(\.slots), pattern)
        #expect(harness.statistics.framesDropped == droppedBeforeLock)
        let sync = harness.shared.displaySyncStatistics()
        #expect(sync.vsyncsPerFrame == Double(pattern.reduce(0, +)) / Double(pattern.count))
        #expect(sync.slips == 0)
    }

    /// `PlayerStatistics.sync` reads the mode in effect: `audio` with nothing loaded and until the display locks, then the
    /// cadence and both speeds.
    @Test func statisticsShowTheModeInEffect() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 60, audio: true)
        let statistics = harness.shared.statistics
        #expect(statistics.sync(nil) == PlayerStatistics.Sync())
        #expect(statistics.sync(harness.shared.displaySyncStatistics()) == PlayerStatistics.Sync())
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        let sync = statistics.sync(harness.shared.displaySyncStatistics())
        #expect(sync.mode == .displayResample)
        #expect(sync.vsyncsPerFrame == 2.5)
        #expect(abs(sync.videoSpeed - 1.001) < 1e-4)
        #expect(abs(sync.audioSpeed - sync.videoSpeed) < 1.2e-3, "Drift correction is at most 0.1%")
        #expect(sync.slips == 0)
    }

    /// A read while the lock is in flight (published, the clock not yet written) shows the cadence and speed, and one
    /// after the unlock reset them shows no cadence rather than 0.
    @Test func statisticsAroundALockShowNoZeroCadence() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 60)
        var inFlight: DisplaySyncStatistics?
        harness.sync.onDisplayWrite {
            inFlight = harness.shared.displaySyncStatistics()
            return true
        }
        #expect(harness.runUntilLocked())
        let sync = try #require(inFlight)
        #expect(sync.isLocked)
        #expect(sync.vsyncsPerFrame == 2.5)
        #expect(abs(sync.videoSpeed - 1.001) < 1e-4)
        harness.shared.statistics.vsyncsPerFrameBits.store(0, ordering: .relaxed)
        #expect(harness.shared.displaySyncStatistics().isLocked)
        #expect(harness.shared.displaySyncStatistics().vsyncsPerFrame == nil)
    }

    /// The statistics outlive a media: locked without audio after a file whose audio followed, the audio speed is 1.
    @Test func noAudioSpeedFromThePreviousMedia() throws {
        let previous = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 60, audio: true)
        #expect(previous.runUntilLocked())
        previous.run(for: 1)
        let followed = previous.shared.displaySyncStatistics().audioSpeed
        #expect(followed != 1)
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 60, statistics: previous.shared.statistics)
        #expect(harness.runUntilLocked())
        #expect(Double(bitPattern: harness.shared.statistics.audioSpeedBits.load(ordering: .relaxed)) == followed)
        #expect(harness.shared.displaySyncStatistics().audioSpeed == 1)
    }

    /// Every span repeats `pattern`, in some phase.
    /// Soft telecine (docs/architecture/engine.md#core-protocols): 23.976 fps film on the 59.94 Hz field grid, its frames 3 and
    /// 2 ticks in turn. Paced on the grid, every frame shows for its ticks: 3 and 2 refreshes at 60 Hz, 6 and 4 at 120 Hz
    /// with the link at 60 Hz; none is skipped.
    @Test(arguments: [(60.0, Int64(1)), (120.0, Int64(2))])
    func softTelecineShowsEachFrameForItsFields(refreshRate: Double, callbackSlots: Int64) throws {
        let grid = FrameRate(60_000, 1001)
        let cadence = try #require(DisplaySyncHarness.cadence(grid, refreshRate: refreshRate))
        #expect(cadence.frames == 1 && cadence.refreshes == Int(callbackSlots), "The link runs at 60 Hz")
        let harness = try DisplaySyncHarness(
            frameRate: FrameRate(24_000, 1001), timeGrid: grid, refreshRate: refreshRate, callbackSlots: callbackSlots
        )
        #expect(harness.runUntilLocked())
        let droppedBeforeLock = harness.statistics.framesDropped
        let locked = try #require(harness.lockedSlot)
        harness.run(for: 30)
        #expect(harness.unlockedVsyncs == 0)
        let spans = Array(harness.spans(from: locked).dropFirst())
        #expect(spans.count > 100)
        let first = try #require(spans.first)
        let index = try #require((0..<Int64(100)).first { harness.frameTime($0).nanoseconds == first.pts })
        let expected = (index..<(index + Int64(spans.count))).map { frame in
            let ticks = Double((harness.frameTime(frame + 1) - harness.frameTime(frame)).nanoseconds) * 60_000 / 1.001e12
            return (pts: harness.frameTime(frame).nanoseconds, slots: callbackSlots * Int64(ticks.rounded()))
        }
        #expect(spans.map(\.pts) == expected.map(\.pts), "Every frame, in order")
        #expect(spans.map(\.slots) == expected.map(\.slots))
        #expect(harness.statistics.framesDropped == droppedBeforeLock)
    }

    static func expectCadence(_ slots: [Int64], _ pattern: [Int64], sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(slots.count > 100, sourceLocation: sourceLocation)
        let phase = try #require(pattern.firstIndex(of: slots[0]), sourceLocation: sourceLocation)
        let deviations = slots.enumerated().filter { $0.element != pattern[($0.offset + phase) % pattern.count] }
        #expect(deviations.isEmpty, "\(deviations.prefix(5))", sourceLocation: sourceLocation)
    }

    /// 25p on 60 Hz has no cadence within 1%: `audio` mode, the Render thread never arms or locks.
    @Test func withoutACadenceItStaysAudio() throws {
        #expect(DisplaySyncHarness.cadence(FrameRate(25), refreshRate: 60) == nil)
        let harness = try DisplaySyncHarness(frameRate: FrameRate(25), refreshRate: 60, audio: true)
        harness.run(for: 10)
        #expect(harness.lockedSlot == nil)
        #expect(harness.shared.displayLock == DisplayLock(bits: 0))
        #expect(harness.renderer?.follower?.isActive != true)
        #expect(harness.shared.displaySyncStatistics() == DisplaySyncStatistics(
            isLocked: false, videoSpeed: 1, audioSpeed: 1, vsyncsPerFrame: nil, slips: 0, faults: 0
        ))
    }
}

/// When it locks and leaves: the hold, faults and their backoff, flapping, and changes.
@Suite(.timeLimit(.minutes(2)))
struct DisplaySyncModeTests {
    /// The grid converges in a second, then the conditions hold for another.
    @Test func locksOnlyAfterTheHold() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        harness.run(for: 1.9)
        #expect(!harness.isLocked)
        harness.run(for: 0.3)
        #expect(harness.isLocked)
    }

    /// An output discontinuity while following faults: the Render thread leaves at its next vsync and waits 10 s, then
    /// 20 s after the next fault.
    @Test func aFaultLeavesAndBacksOff() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        for (fault, hold) in [(UInt64(1), 10.0), (2, 20.0)] {
            harness.jumpSampleTime(by: 100)
            harness.run(for: 0.05)
            #expect(!harness.isLocked)
            #expect(harness.shared.displaySyncStatistics().faults == fault)
            harness.run(for: hold - 0.5) { harness.isLocked }
            #expect(!harness.isLocked, "Backs off \(hold) s")
            #expect(harness.runUntilLocked(within: 1.5))
            harness.run(for: 1)
        }
    }

    /// A condition that fails every half second never holds for a second.
    @Test func flappingNeverLocks() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        for index in 0..<20 {
            harness.shared.audioPassthrough.store(index.isMultiple(of: 2), ordering: .relaxed)
            harness.run(for: 0.5)
            #expect(!harness.isLocked)
        }
        #expect(harness.lockedSlot == nil)
    }

    /// A rate change (with its new cadence: 4 refreshes per frame at 1.25×) or a new source rate leaves at once and locks
    /// again after the hold.
    @Test(arguments: [(1.25, FrameRate(24), 4.0), (1, FrameRate(120_000, 1001), 1)])
    func aNewCadenceLeavesAndLocksAfterTheHold(rate: Double, frameRate: FrameRate, vsyncsPerFrame: Double) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        if rate != 1 { harness.sync.setRate(rate) }
        harness.loop.setCadence(DisplaySyncHarness.cadence(frameRate, refreshRate: 120, rate: rate))
        harness.run(for: 0.01)
        #expect(!harness.isLocked)
        harness.run(for: 0.9) { harness.isLocked }
        #expect(!harness.isLocked)
        #expect(harness.runUntilLocked(within: 0.3))
        #expect(harness.shared.displaySyncStatistics().vsyncsPerFrame == vsyncsPerFrame)
        let speed = try rate * #require(DisplaySyncHarness.cadence(frameRate, refreshRate: 120, rate: rate).map(\.speed))
        #expect(abs(harness.sync.clock.anchor().rate / speed - 1) < 1e-4)
    }

    /// Paused, the loop stops vsync. Pause and play keep the hold, and the grid, which vsync resumes on: the first vsyncs
    /// after play lock again.
    @Test(arguments: [true, false])
    func pauseAndPlayLockAgainWithoutAHold(audio: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: audio)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.pause()
        harness.run(for: 2)
        #expect(!harness.isLocked)
        #expect(!harness.presenter.isActive, "Vsync stopped")
        harness.play()
        #expect(harness.runUntilLocked(within: 0.1))
        #expect(harness.shared.displaySyncStatistics().faults == 0, "Paused, audio does not follow, so nothing faults")
    }

    /// Without audio, a pause and a play between two vsyncs: the host driver starts the clock again; the next vsync
    /// finds its own write gone, leaves, and locks again from the clock as it runs, never stepping it.
    @Test func pauseAndPlayBeforeTheNextVSyncWithoutAudio() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        let before = harness.sync.clock.anchor()
        harness.pause()
        harness.play()
        let resumed = harness.sync.clock.anchor()
        #expect(resumed.rate == 1, "The host driver started it at the playback rate")
        #expect(resumed.media == before.media(at: harness.now))
        harness.run(for: 0.01)
        #expect(harness.isLocked)
        let locked = harness.sync.clock.anchor()
        #expect(abs(locked.rate - 1.001) < 2e-4)
        #expect(abs(locked.media - resumed.media(at: locked.hostTime)) <= 1, "Not stepped")
    }
}

/// Speeds, minutes of playback, and the A/V offset.
@Suite(.timeLimit(.minutes(4)))
struct DisplaySyncLongRunTests {
    /// The video speed at the measured refresh rate must be within 1% to lock.
    @Test(arguments: [(1.009, true), (1.011, false), (0.991, true), (0.989, false)])
    func locksWithinOnePercent(speed: Double, locks: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120, speed: speed)
        #expect(harness.runUntilLocked() == locks)
        if locks { #expect(abs(harness.shared.displaySyncStatistics().videoSpeed - speed) < 1e-4) }
    }

    /// Locked, it stays within 1.2%.
    @Test func staysLockedWithinTheLeaveBand() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120, speed: 1.009)
        #expect(harness.runUntilLocked())
        harness.setRefreshPeriod(1e9 / 120 / 1.0115)
        harness.run(for: 60)
        #expect(harness.isLocked && harness.unlockedVsyncs == 0)
        harness.setRefreshPeriod(1e9 / 120 / 1.013)
        harness.run(for: 30) { !harness.isLocked }
        #expect(!harness.isLocked)
    }

    /// A minute with audio: no frame dropped or off its cadence, audio within 2 ms of the clock, under two clock writes a
    /// second, and the audio resampled at the video speed with the device's 50 ppm corrected.
    @Test(arguments: [
        (FrameRate(120_000, 1001), 120.0, [Int64(1)]),
        (FrameRate(24_000, 1001), 60.0, [Int64(3), Int64(2)]),
    ])
    func aMinuteWithAudio(frameRate: FrameRate, refreshRate: Double, pattern: [Int64]) throws {
        let harness = try DisplaySyncHarness(frameRate: frameRate, refreshRate: refreshRate, audio: true)
        #expect(harness.runUntilLocked())
        let locked = try #require(harness.lockedSlot)
        let writes = harness.clockWrites
        harness.run(for: 60)
        #expect(harness.unlockedVsyncs == 0)
        try DisplaySyncCadenceTests.expectCadence(harness.spans(from: locked).dropFirst().map(\.slots), pattern)
        #expect(harness.statistics.framesDropped == 0)
        #expect(harness.statistics.audioUnderruns == 0)
        #expect(harness.followedCallbacks > 5500)
        #expect(harness.writesWhileFollowing == 0)
        #expect(harness.worstAudioError < 2_000_000)
        #expect(harness.clockWrites - writes < 120, "Gliding in steps of 1e-5, then rare")
        let sync = harness.shared.displaySyncStatistics()
        #expect(sync.faults == 0 && sync.slips == 0)
        #expect(abs(sync.audioSpeed - 1.001 / (1 + 50e-6)) < 2e-5)
        expectSlew(harness, around: 1.001)
    }

    /// At playback rate 1.25 the output pulls through its time-stretcher in chunks: 23.976p plays at 4 refreshes per
    /// frame on 120 Hz, and audio follows at the video speed as at rate 1.
    @Test func aRateOtherThanOneFollowsThroughTheTimeStretcher() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true, rate: 1.25)
        #expect(harness.runUntilLocked())
        let locked = try #require(harness.lockedSlot)
        harness.run(for: 30)
        #expect(harness.unlockedVsyncs == 0)
        try DisplaySyncCadenceTests.expectCadence(harness.spans(from: locked).dropFirst().map(\.slots), [4])
        #expect(harness.statistics.framesDropped == 0)
        #expect(harness.statistics.audioUnderruns == 0)
        #expect(harness.followedCallbacks > 2500)
        #expect(harness.writesWhileFollowing == 0)
        #expect(harness.worstAudioError < 2_000_000)
        let sync = harness.shared.displaySyncStatistics()
        #expect(sync.faults == 0 && sync.slips == 0)
        #expect(sync.vsyncsPerFrame == 4)
        #expect(abs(sync.audioSpeed - 1.001 / (1 + 50e-6)) < 2e-5)
        expectSlew(harness, around: 1.25 * 1.001)
    }

    /// A device 1.5‰ fast, beyond the 1‰ drift correction: once it stayed at its limit for 10 s, it leaves without a
    /// fault, before audio is 20 ms off, and backs off as after one.
    @Test func aDeviceBeyondTheDriftLimitLeavesWithoutAFault() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true, deviceOffset: 1.5e-3)
        #expect(harness.runUntilLocked())
        harness.run(for: 30) { !harness.isLocked }
        #expect(!harness.isLocked)
        #expect(harness.shared.displaySyncDriftLimits.load(ordering: .relaxed) == 1)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
        #expect(harness.worstAudioError > 4_000_000 && harness.worstAudioError < 20_000_000)
        harness.run(for: 9) { harness.isLocked }
        #expect(!harness.isLocked, "Backs off")
    }

    /// The clock slews, never steps, until the A/V offset is about 0 within 45 s, with frames from 24 Hz callbacks (from
    /// 20.3 ms, near the worst of ±V/2), 120 Hz callbacks, or at 3:2; its rate glides by at most 1e-4 per 100 ms, and then
    /// stays within 1e-4 of the refresh rate's.
    @Test(arguments: [
        (FrameRate(24), 120.0, Int64(5), 12_000_000.0),
        (FrameRate(24), 120.0, Int64(1), 3_100_000.0),
        (FrameRate(24_000, 1001), 60.0, Int64(1), 3_100_000.0),
    ])
    func theOffsetConverges(frameRate: FrameRate, refreshRate: Double, callbackSlots: Int64, phase: Double) throws {
        let harness = try DisplaySyncHarness(frameRate: frameRate, refreshRate: refreshRate, callbackSlots: callbackSlots, phase: phase)
        #expect(harness.runUntilLocked())
        let locked = try #require(harness.lockedSlot)
        let speed = try #require(DisplaySyncHarness.cadence(frameRate, refreshRate: refreshRate)).speed
        harness.run(for: 45)
        let offsets = harness.offsets(from: locked)
        let initial = try #require(offsets.first)
        let final = try #require(offsets.last)
        #expect(abs(initial) > (callbackSlots == 5 ? 20_000_000 : 2_000_000), "Starts off")
        #expect(abs(final) <= 1_000_000)
        expectSlew(harness, around: speed)
        #expect(harness.steepestRateChange(within: 0.1) <= speed * 1.1e-4, "Glides")
        #expect(harness.unlockedVsyncs == 0)
        harness.forgetLock()
        harness.run(for: 10)
        #expect(harness.rates.low >= speed * (1 - 1.1e-4) && harness.rates.high <= speed * (1 + 1.1e-4))
        #expect(abs(harness.offsets(from: harness.nextSlot - 240).last ?? .infinity) <= 1_000_000)
    }
}

/// The clock's rates since the lock stayed within the catch-up slew of `rate`.
func expectSlew(_ harness: DisplaySyncHarness, around rate: Double, sourceLocation: SourceLocation = #_sourceLocation) {
    let band = DisplaySync.maximumCatchUpSlew + 1e-5
    #expect(harness.rates.low >= rate * (1 - band) && harness.rates.high <= rate * (1 + band), "\(harness.rates)", sourceLocation: sourceLocation)
}

/// Skipped callbacks, a callback rate change, and jittery latency.
@Suite(.timeLimit(.minutes(2)))
struct DisplaySyncDisturbanceTests {
    /// 1 of every 50 callbacks skipped, plus 16.7 ms and 33 ms jumps in bursts: frames start at their slot or the first
    /// callback after it, none is dropped, and the clock neither speeds up nor slows down.
    @Test func skippedCallbacksNeitherSpeedUpNorSlowDown() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        let locked = try #require(harness.lockedSlot)
        let skipped: (Int64) -> Bool = { slot in
            slot.isMultiple(of: 50) || (slot % 600 >= 300 && slot % 600 < 330 && (slot % 4 == 1 || slot % 8 >= 5))
        }
        harness.skips = skipped
        harness.run(for: 30)
        let spans = harness.spans(from: locked).dropFirst()
        let first = try #require(spans.first)
        for (index, span) in spans.enumerated() {
            var expected = first.slot + 5 * Int64(index)
            while skipped(expected) {
                expected += 1
            }
            #expect(span.slot == expected)
        }
        #expect(harness.statistics.framesDropped == 0)
        #expect(harness.shared.displaySyncStatistics().slips == 0)
        expectSlew(harness, around: 1)
        #expect(harness.unlockedVsyncs == 0)
    }

    /// One presentation a third of a refresh off the grid is irregular, not a slip: neither it nor the next, measured from
    /// it, moves the lattice or the clock.
    @Test func oneOffGridPresentationIsNotASlip() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 30)
        let late = harness.nextSlot + 10
        let shift = Int64(0.35 * harness.refreshPeriod)
        harness.jitter = { $0 == late ? shift : 0 }
        let writes = harness.clockWrites
        harness.run(for: 2)
        #expect(harness.shared.displaySyncStatistics().slips == 0)
        #expect(harness.unlockedVsyncs == 0)
        #expect(harness.clockWrites == writes)
    }

    /// The grid moves by 40% of a refresh, as a link that restarts at another phase: a slip. The lattice starts again
    /// from the clock, which is never stepped, so frames keep their cadence and the offset converges again.
    @Test func aSlipStartsTheLatticeAgainFromTheClock() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 30)
        let before = try #require(harness.offsets(from: harness.nextSlot - 120).last)
        harness.shiftGrid(by: 0.4 * harness.refreshPeriod)
        let from = harness.nextSlot
        harness.run(for: 45)
        #expect(harness.shared.displaySyncStatistics().slips == 1)
        #expect(harness.unlockedVsyncs == 0)
        let offsets = harness.offsets(from: from)
        #expect(offsets.dropFirst(2).allSatisfy { abs($0) <= abs(before) + 0.5 * harness.refreshPeriod })
        #expect(abs(offsets.last ?? .infinity) <= 1_000_000)
        #expect(harness.spans(from: from).dropFirst(3).allSatisfy { $0.slots == 5 })
        expectSlew(harness, around: 1)
    }

    /// The link moves between 24 Hz and 120 Hz callbacks while locked: it stays locked on the same lattice, frames keep
    /// their cadence but at the switch, and the offset converges again: at 24 Hz callbacks the frame changes only at a
    /// callback, so it can start up to 2.5 refreshes off.
    @Test func theCallbackRateChangesWhileLocked() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120, callbackSlots: 5)
        #expect(harness.runUntilLocked())
        harness.run(for: 45)
        for slots in [Int64(1), 5, 1] {
            harness.callbackSlots = slots
            let from = harness.nextSlot
            harness.run(for: 45)
            #expect(harness.spans(from: from).dropFirst(3).allSatisfy { $0.slots == 5 })
            let offset = try #require(harness.offsets(from: from).last)
            #expect(abs(offset) <= 1_000_000)
        }
        #expect(harness.unlockedVsyncs == 0)
        #expect(harness.statistics.framesDropped == 0)
        #expect(harness.shared.displaySyncStatistics().slips == 0)
        expectSlew(harness, around: 1)
    }

    /// A presentation latency that jitters by up to ±1.5 ms, with a present 40 ms late every 2.9 s, and timestamps that
    /// jitter by ±50 µs: the latency taken at lock stands, so the clock is not written for them; a lasting 5 ms change
    /// is slewed in.
    @Test func jitteryLatency() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        var mean: Int64 = 4_000_000
        harness.latencySample = { slot in slot % 348 == 0 ? 40_000_000 : mean + (slot * 7919 % 3001 - 1500) * 1000 }
        harness.jitter = { slot in (slot * 104_729 % 101 - 50) * 1000 }
        #expect(harness.runUntilLocked())
        let locked = try #require(harness.lockedSlot)
        harness.run(for: 25)
        let writes = harness.clockWrites
        harness.run(for: 30)
        #expect(harness.clockWrites - writes < 10)
        mean = 9_000_000
        harness.run(for: 30)
        try DisplaySyncCadenceTests.expectCadence(harness.spans(from: locked).dropFirst().map(\.slots), [5])
        #expect(harness.unlockedVsyncs == 0)
        #expect(harness.worstAudioError < 2_000_000)
        expectSlew(harness, around: 1.001)
        let offset = try #require(harness.offsets(from: locked).last)
        #expect(abs(offset) <= 1_000_000)
    }
}

/// Writes by other threads between two of the display's (docs/architecture/engine.md#clock-and-av-sync: each write is based on
/// the display's own last one).
@Suite(.timeLimit(.minutes(2)))
struct DisplaySyncRaceTests {
    /// `setRate` writes the clock before its cadence reaches the Render thread: the next vsync leaves without writing the
    /// old rate back, and nothing locks until the new cadence arrives.
    @Test func setRateBeforeItsCadenceArrives() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.sync.setRate(1.25)
        let written = harness.sync.clock.anchor()
        harness.run(for: 0.01)
        #expect(!harness.isLocked)
        #expect(harness.sync.clock.anchor() == written)
        harness.run(for: 3)
        #expect(!harness.isLocked)
        #expect(harness.sync.clock.anchor() == written)
        harness.loop.setCadence(DisplaySyncHarness.cadence(FrameRate(24), refreshRate: 120, rate: 1.25))
        #expect(harness.runUntilLocked(within: 1.5))
    }

    /// `setRate` stores the rate before it writes the clock: audio that reads the two between them sees a speed out of
    /// the resampler's band, and leaves without a fault.
    @Test func aRateChangeInFlightIsNotAFault() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        #expect(harness.isFollowing)
        harness.shared.rateBits.store(1.25.bitPattern, ordering: .relaxed)
        harness.run(for: 0.011)
        #expect(!harness.isFollowing)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
    }

    /// An audio fault while the display's write is in flight: the fault counts before the Audio render thread's clock
    /// write. Whichever write lands, the display leaves (or never locks) and backs off, and never overwrites the audio's.
    @Test(arguments: [true, false])
    func anAudioFaultWhileALockIsInFlight(audioWriteLands: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        // Pause and play, so the next vsync locks again, writing the clock.
        harness.sync.pause()
        harness.sync.play()
        try expectFault(harness, landing: audioWriteLands)
    }

    /// The same while a correction is in flight: a latency step makes the clock slew, which writes it.
    @Test(arguments: [true, false])
    func anAudioFaultWhileATickIsInFlight(audioWriteLands: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120)
        #expect(harness.runUntilLocked())
        // Settled on its offset, so the step makes it slew.
        harness.run(for: 45)
        harness.latencySample = { _ in 10_000_000 }
        #expect(harness.isLocked, "So the display's next write is a correction")
        try expectFault(harness, landing: audioWriteLands)
    }

    /// Another writer holds the clock's writer flag without writing (`play()` while it runs) as the display corrects
    /// the rate: nothing was written, so it stays locked and writes at the next vsync.
    @Test func aWriterFlagHeldElsewhereKeepsTheLock() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120, callbackSlots: 5, phase: 22_000_000)
        #expect(harness.runUntilLocked())
        // Catching up on the offset, so each vsync changes the rate.
        harness.run(for: 0.3)
        let version = harness.sync.clock.currentVersion
        harness.sync.clock.update { _ in
            harness.run(for: 0.1) { true }
            return nil
        }
        #expect(harness.isLocked)
        #expect(harness.sync.clock.currentVersion == version)
        harness.run(for: 0.1) { true }
        #expect(harness.isLocked)
        #expect(harness.sync.clock.currentVersion != version, "Written at the next vsync")
    }

    /// The control plane writes the clock while audio follows 8 ms ahead: the display leaves, and locks again only once
    /// audio, steering, is within 2 ms of the clock, not on what audio reported before the lock.
    @Test func aSoftUnlockLocksAgainOnlyOnAFreshAudioError() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.gapAudio(by: 8_000_000)
        harness.run(for: 0.5)
        #expect(harness.isLocked && harness.isFollowing)
        harness.sync.setRate(1)
        harness.run(for: 0.02)
        #expect(!harness.isLocked)
        harness.forgetLock()
        #expect(harness.runUntilLocked(within: 30))
        #expect(abs(harness.shared.audioClockError(in: 1) ?? .max) < 2_000_000)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
    }

    /// At the display's next write, the Audio render thread faults, and writes the clock first if `landing`.
    private func expectFault(_ harness: DisplaySyncHarness, landing: Bool) throws {
        let audio = ClockAnchor(hostTime: harness.now, media: 123_456_789, rate: 1)
        var fired = false
        harness.sync.onDisplayWrite {
            harness.shared.displaySyncFaults.wrappingAdd(1, ordering: .releasing)
            if landing { harness.sync.clock.trySet(audio, since: harness.sync.clock.currentVersion) }
            fired = true
            return true
        }
        harness.run(for: 1) { fired }
        #expect(fired)
        if landing { #expect(harness.sync.clock.anchor() == audio, "The display's write and its unlock failed") }
        harness.run(for: 0.02)
        #expect(!harness.isLocked)
        harness.run(for: 9) { harness.isLocked }
        #expect(!harness.isLocked, "Backs off")
        #expect(harness.runUntilLocked(within: 2))
    }
}

/// Seeks, stalls, the ends of audio and video, and the audio states that never lock.
@Suite(.timeLimit(.minutes(2)))
struct DisplaySyncLifecycleTests {
    /// A seek leaves; the new generation locks again as soon as its audio runs the clock, without a hold, and its frames
    /// keep their cadence.
    @Test func aSeekWhileLockedLocksAgainWithoutAHold() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.forgetLock()
        harness.seek(toFrame: 2400)
        harness.run(for: 0.01)
        #expect(!harness.isLocked)
        #expect(harness.runUntilLocked(within: 0.5))
        let locked = try #require(harness.lockedSlot)
        harness.run(for: 30)
        try DisplaySyncCadenceTests.expectCadence(harness.spans(from: locked).dropFirst().map(\.slots), [5])
        #expect(harness.unlockedVsyncs == 0)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
        #expect(harness.worstAudioError < 2_000_000)
    }

    /// Vsync stalls for a second: the fallback consumes frames on the clock, which runs on at the locked rate; vsync
    /// resumes on the same lattice, without a slip, still locked.
    @Test func catchUpWhileLocked() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        let rate = harness.sync.clock.anchor().rate
        harness.stall(for: 1)
        #expect(harness.isLocked)
        #expect(harness.sync.clock.anchor().rate == rate)
        #expect(harness.statistics.framesHidden > 0)
        let from = harness.nextSlot
        harness.run(for: 10)
        #expect(harness.unlockedVsyncs == 0)
        try DisplaySyncCadenceTests.expectCadence(harness.spans(from: from).dropFirst().map(\.slots), [5])
        #expect(harness.shared.displaySyncStatistics().slips == 0)
        // At most the frame due between the last catch-up and the first image after it, as without display-resample.
        #expect(harness.statistics.framesDropped <= 1)
    }

    /// Audio ends first: the display keeps the clock at its speed, without a fault; once video drains it leaves and puts
    /// the clock back at the playback rate.
    @Test func audioEndsThenVideoDrains() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.endAudio()
        harness.run(for: 1)
        #expect(harness.audioDrained)
        let audioWrites = harness.audioWrites
        harness.run(for: 4)
        #expect(harness.audioWrites == audioWrites, "Audio no longer writes the clock")
        #expect(harness.isLocked && harness.unlockedVsyncs == 0)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
        #expect(abs(harness.sync.clock.anchor().rate - 1.001) < 2e-4)
        harness.endVideo()
        harness.run(for: 5)
        #expect(harness.videoDrained)
        #expect(!harness.isLocked)
        #expect(harness.sync.clock.anchor().rate == 1)
    }

    /// Without audio, video drained leaves and puts the clock back at the playback rate.
    @Test func videoDrainedLeaves() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120)
        #expect(harness.runUntilLocked())
        harness.endVideo()
        harness.run(for: 5)
        #expect(harness.videoDrained)
        #expect(!harness.isLocked)
        #expect(harness.sync.clock.anchor().rate == 1)
    }

    /// Audio that runs dry while following faults; the clock holds where the audio stopped.
    @Test func anUnderrunWhileFollowingFaults() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.feedsAudio = false
        harness.run(for: 1)
        #expect(!harness.isLocked)
        #expect(harness.shared.displaySyncStatistics().faults == 1)
        #expect(harness.statistics.audioUnderruns == 1)
        #expect(!harness.sync.clock.anchor().isRunning)
    }

    /// A gap in the audio stream: under 20 ms, drift correction closes it while locked; over, it faults.
    @Test(arguments: [(Int64(5_000_000), false), (Int64(30_000_000), true)])
    func aGapInTheAudio(gap: Int64, faults: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.gapAudio(by: gap)
        harness.run(for: 1)
        #expect(harness.shared.displaySyncStatistics().faults == (faults ? 1 : 0))
        #expect(harness.isLocked != faults)
        harness.run(for: 19)
        if !faults {
            #expect(harness.unlockedVsyncs == 0)
            #expect(abs(harness.renderer?.follower?.lastError ?? .max) < 1_000_000, "Closed")
        }
    }

    /// The output changes format while locked (a new renderer on a new ring): the display leaves for the audio's write
    /// and locks again, and the new renderer follows; one for passthrough leaves for good.
    @Test(arguments: [false, true])
    func aNewRendererWhileLocked(passthrough: Bool) throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24_000, 1001), refreshRate: 120, audio: true)
        #expect(harness.runUntilLocked())
        harness.run(for: 1)
        harness.replaceRenderer(sampleRate: 44_100, passthrough: passthrough)
        harness.forgetLock()
        guard !passthrough else {
            harness.run(for: 5)
            #expect(harness.lockedSlot == nil)
            #expect(harness.renderer?.follower == nil)
            return
        }
        #expect(harness.runUntilLocked(within: 2))
        harness.run(for: 10)
        #expect(harness.isLocked && harness.isFollowing)
        #expect(harness.writesWhileFollowing == 0)
        #expect(harness.worstAudioError < 2_000_000)
        #expect(harness.shared.displaySyncStatistics().faults == 0)
        #expect(harness.statistics.audioUnderruns == 0)
    }

    /// Passthrough bursts cannot be resampled: published when the renderer is installed, it never locks, and audio never
    /// goes through the resampler.
    @Test func passthroughNeverLocks() throws {
        let harness = try DisplaySyncHarness(frameRate: FrameRate(24), refreshRate: 120, audio: true, passthrough: true)
        #expect(harness.passthroughPublished)
        harness.run(for: 10)
        #expect(harness.lockedSlot == nil)
        #expect(harness.renderer?.follower == nil)
    }
}

/// The Audio render thread's drift correction (`DisplayFollower`).
struct DisplayFollowerTests {
    let follower = DisplayFollower(format: PCMFormat(sampleRate: 48_000, channelCount: 2))

    /// Audio ahead of the clock plays slower, behind plays faster, by the error over 4 s, at most 0.1%: the ratio stays
    /// within 0.1% of the video speed even 15 ms off.
    @Test(arguments: [(Int64(1_000_000), 1 - 2.5e-4), (Int64(-1_000_000), 1 + 2.5e-4), (Int64(15_000_000), 0.999), (Int64(-15_000_000), 1.001)])
    func driftFollowsTheError(error: Int64, factor: Double) {
        #expect(follower.follow(speed: 1.001, error: error, frames: 512) == .follow(1.001 * factor))
    }

    /// At its limit for 10 s, it leaves rather than drift on until a fault.
    @Test func driftAtItsLimitLeaves() {
        for _ in 0..<(10 * 48_000 / 512) {
            #expect(follower.follow(speed: 1, error: 15_000_000, frames: 512) != .driftLimit)
        }
        #expect(follower.follow(speed: 1, error: 15_000_000, frames: 512) == .driftLimit)
    }

    /// A clock speed outside the resampler's band (the instant of a rate change) is left, not resampled.
    @Test func aSpeedOutsideTheBandIsNotFollowed() {
        #expect(follower.follow(speed: 1.25, error: 0, frames: 512) == .outOfBand)
    }

    /// Media at a fractional position comes from the run it lies in, across a jump in media.
    @Test func segmentsMapPositionsToMedia() {
        var segments = PCMSegments(sampleRate: 48_000)
        segments.record(media: 1_000_000_000, at: 0)
        segments.record(media: 1_000_000_000 + 20_833, at: 1)
        segments.record(media: 5_000_000_000, at: 480)
        #expect(segments.media(at: 240.5) == Int64(1_005_010_416))
        #expect(segments.media(at: 480) == Int64(5_000_000_000))
        #expect(segments.media(at: 960) == Int64(5_010_000_000))
    }

    /// Older runs are forgotten: media before them is unknown, which faults rather than guesses.
    @Test func forgottenRunsAreUnknown() {
        var segments = PCMSegments(sampleRate: 48_000)
        for run in 0..<(PCMSegments.capacity + 1) {
            segments.record(media: Int64(run) * 1_000_000_000, at: run * 10)
        }
        #expect(segments.media(at: 5) == nil)
        #expect(segments.media(at: 15) == Int64(1_000_104_166))
    }
}

struct DisplayDriverTests {
    /// `display` only for the locked generation, and only while the clock runs, so a stopped clock is started as before.
    @Test func displayDrivesOnlyTheLockedGenerationWhileRunning() {
        let host = ManualHostClock()
        let shared = PlaybackAtomics(statistics: PlaybackStatistics())
        shared.setTracks(video: true, audio: true)
        let sync = SyncController(clock: PlaybackClock(hostClock: host), shared: shared)
        sync.hold(at: 0)
        shared.publishDisplayLock(DisplayLock(generation: 1, serial: 1, isArmed: true, isLocked: true))
        #expect(sync.driver(in: 1) == .audio, "Stopped")
        sync.clock.set(ClockAnchor(hostTime: host.now(), media: 0, rate: 1))
        #expect(sync.driver(in: 1) == .display)
        #expect(sync.driver(in: 2) == .audio)
        shared.publishDisplayLock(DisplayLock(generation: 1, serial: 1, isArmed: true, isLocked: false))
        #expect(sync.driver(in: 1) == .audio)
    }
}
