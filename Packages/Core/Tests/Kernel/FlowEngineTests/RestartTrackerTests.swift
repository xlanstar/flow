@testable import FlowEngine
import FlowMedia
import Testing

struct RestartTrackerTests {
    static let waitLimit = 0.1

    func pending() -> RestartTracker {
        var tracker = RestartTracker(displayWaitLimit: Self.waitLimit)
        tracker.begin()
        return tracker
    }

    /// `milliseconds` after an arbitrary origin.
    func time(_ milliseconds: UInt64) -> HostTime {
        HostTime(nanoseconds: (10_000 + milliseconds) * 1_000_000)
    }

    @Test func playingRestartWaitsForTheFrameAndAudio() {
        var tracker = pending()
        var progress = PlaybackProgress(hasVideo: true, hasAudio: true, videoQueued: true)
        #expect(tracker.update(progress, at: time(0), running: true, displaying: true) == [])
        progress.videoDisplayed = true
        #expect(tracker.update(progress, at: time(10), running: true, displaying: true) == [])
        progress.audioStarted = true
        #expect(tracker.update(progress, at: time(20), running: true, displaying: true) == .restarted)
        #expect(!tracker.isPending)
        // Reported once.
        #expect(tracker.update(progress, at: time(30), running: true, displaying: true) == [])
    }

    @Test func pausedRestartIgnoresAudio() {
        var tracker = pending()
        let progress = PlaybackProgress(hasVideo: true, hasAudio: true, videoQueued: true, videoDisplayed: true)
        #expect(tracker.update(progress, at: time(0), running: false, displaying: true) == .restarted)
    }

    /// The display target has no size yet, so no pipeline will draw the frame.
    @Test func queuedFrameCountsWithoutADisplayPipeline() {
        var tracker = pending()
        let progress = PlaybackProgress(hasVideo: true, hasAudio: false, videoQueued: true)
        #expect(tracker.update(progress, at: time(0), running: false, displaying: false) == .restarted)
    }

    /// A throttled display link (occluded window) gets `displayWaitLimit` from the first queued frame to draw it.
    @Test func queuedFrameCountsOnceTheDisplayIsLate() {
        var tracker = pending()
        let empty = PlaybackProgress(hasVideo: true, hasAudio: false)
        #expect(tracker.update(empty, at: time(0), running: false, displaying: true) == [])
        let queued = PlaybackProgress(hasVideo: true, hasAudio: false, videoQueued: true)
        #expect(tracker.update(queued, at: time(500), running: false, displaying: true) == [])
        #expect(tracker.update(queued, at: time(590), running: false, displaying: true) == [])
        #expect(tracker.update(queued, at: time(600), running: false, displaying: true) == .restarted)
    }

    @Test func beginRestartsTheDisplayWait() {
        var tracker = pending()
        let queued = PlaybackProgress(hasVideo: true, hasAudio: false, videoQueued: true)
        #expect(tracker.update(queued, at: time(0), running: false, displaying: true) == [])
        // The next seek's frame waits its own limit.
        tracker.begin()
        #expect(tracker.update(queued, at: time(90), running: false, displaying: true) == [])
        #expect(tracker.update(queued, at: time(180), running: false, displaying: true) == [])
        #expect(tracker.update(queued, at: time(190), running: false, displaying: true) == .restarted)
    }

    /// Seeking past the end of a track: it ends without a frame or sample, and the other track plays on.
    @Test(arguments: [
        PlaybackProgress(hasVideo: true, hasAudio: true, videoDrained: true, audioStarted: true),
        PlaybackProgress(hasVideo: true, hasAudio: true, videoQueued: true, videoDisplayed: true, audioDrained: true),
    ])
    func endedTrackCountsAsReady(progress: PlaybackProgress) {
        var tracker = pending()
        #expect(tracker.update(progress, at: time(0), running: true, displaying: true) == .restarted)
    }

    @Test(arguments: [
        (PlaybackProgress(hasVideo: true, hasAudio: false), true),
        (PlaybackProgress(hasVideo: false, hasAudio: true), true),
        (PlaybackProgress(hasVideo: false, hasAudio: true, audioStarted: true), false),
    ])
    func singleTrackRestart(progress: PlaybackProgress, pending: Bool) {
        var tracker = self.pending()
        _ = tracker.update(progress, at: time(0), running: true, displaying: true)
        #expect(tracker.isPending == pending)
    }

    @Test func endsWhenEveryTrackPlayedOutWhileRunning() {
        var tracker = RestartTracker(displayWaitLimit: Self.waitLimit)
        var progress = PlaybackProgress(hasVideo: true, hasAudio: true, videoDisplayed: true, videoDrained: true, audioStarted: true)
        #expect(tracker.update(progress, at: time(0), running: true, displaying: true) == [])
        progress.audioDrained = true
        #expect(tracker.update(progress, at: time(0), running: false, displaying: true) == [], "Paused playback does not end")
        #expect(tracker.update(progress, at: time(0), running: true, displaying: true) == .ended)
    }

    /// A playing seek to the end restarts and ends in the same update.
    @Test func seekToTheEndRestartsAndEnds() {
        var tracker = pending()
        let progress = PlaybackProgress(hasVideo: true, hasAudio: true, videoDrained: true, audioDrained: true)
        #expect(tracker.update(progress, at: time(0), running: true, displaying: true) == [.restarted, .ended])
    }

    @Test func cancelDropsThePendingRestart() {
        var tracker = pending()
        tracker.cancel()
        let progress = PlaybackProgress(hasVideo: true, hasAudio: false, videoDisplayed: true)
        #expect(tracker.update(progress, at: time(0), running: false, displaying: true) == [])
    }
}
