@testable import FlowLibrary
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

/// docs/settings.md#playback-history.
@MainActor
struct PlaybackHistoryTests {
    let engine = StubEngine()
    let history: PlaybackHistory
    let movie = URL(filePath: "/movies/a.mkv")
    let other = URL(filePath: "/movies/b.mkv")

    init() {
        history = PlaybackHistory(player: engine.player, storeURL: nil)
    }

    private func open(_ url: URL) async throws {
        let start = await history.start(for: url)
        try await engine.player.execute(.load, LoadRequest(url, start: start))
    }

    @Test func resumesWhereAFileStopped() async throws {
        try await open(movie)
        #expect(engine.loads.last?.start == nil)
        engine.play(to: 42)
        // Another file: the first one's position is saved.
        try await open(other)
        try await open(movie)
        #expect(engine.loads.last?.start == MediaTime(seconds: 42))
    }

    @Test func savesOnPauseAndSeek() async throws {
        try await open(movie)
        engine.play(to: 20)
        try await engine.player.execute(.pause)
        await history.flush()
        #expect(try await history.storedPosition(of: movie) == MediaTime(seconds: 20))

        try await engine.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 70)))
        await history.waitForWrites()
        #expect(try await history.storedPosition(of: movie) == MediaTime(seconds: 70))
    }

    @Test func savesWhilePlayingAtMostEveryInterval() async throws {
        try await open(movie)
        engine.play(to: 30)
        // The load's restart saved 0; playing saves again only after 30 seconds.
        #expect(try await history.storedPosition(of: movie) == .zero)

        let frequent = PlaybackHistory(player: engine.player, storeURL: nil, saveInterval: .zero)
        try await engine.player.execute(.load, LoadRequest(other))
        engine.play(to: 31)
        #expect(try await frequent.storedPosition(of: other) == MediaTime(seconds: 31))
    }

    @Test func aFailedLoadLeavesNoRecord() async throws {
        engine.player.publish(.playbackPath, movie.playbackPath)
        engine.player.publish(.playbackState, .error)
        engine.player.publish(.playbackPath, nil)
        #expect(try await history.storedPosition(of: movie) == nil)
        #expect(try await history.store()?.entry(for: movie.playbackPath) == nil)
    }

    @Test func startsOverAfterTheEnd() async throws {
        try await open(movie)
        engine.play(to: 50)
        engine.reachEnd()
        try await engine.player.execute(.stop)
        try await open(movie)
        #expect(engine.loads.last?.start == nil)
    }

    @Test func reopeningTheFilePlayingResumesItsNewestPosition() async throws {
        try await open(movie)
        engine.play(to: 33)
        try await open(movie)
        #expect(engine.loads.last?.start == MediaTime(seconds: 33))
    }

    @Test func savesBeforeQuitting() async throws {
        try await open(movie)
        engine.play(to: 12)
        await history.flush()
        #expect(try await history.storedPosition(of: movie) == MediaTime(seconds: 12))
    }

    @Test func recentFilesIncludeSavesNotYetWritten() async throws {
        try await open(movie)
        engine.play(to: 42)
        try await open(other)
        let recent = await history.recent(limit: 10)
        #expect(Set(recent.map(\.path)) == [movie.playbackPath, other.playbackPath])
        #expect(recent.first { $0.path == movie.playbackPath }?.resumePosition == MediaTime(seconds: 42))
        #expect(await history.recent(limit: 1).count == 1)
    }

    @Test func forgettingDropsSavesNotYetWritten() async throws {
        try await open(movie)
        engine.play(to: 42)
        // Saves the position; not written until this test awaits.
        engine.player.publish(.playbackPath, nil)
        await history.forget(movie.playbackPath)
        #expect(try await history.store()?.entry(for: movie.playbackPath) == nil)
        try await open(movie)
        #expect(engine.loads.last?.start == nil)
    }

    @Test func forgettingEveryFile() async throws {
        try await open(movie)
        engine.play(to: 42)
        try await open(other)
        engine.play(to: 50)
        engine.player.publish(.playbackPath, nil)
        await history.forgetAll()
        #expect(await history.recent(limit: 10).isEmpty)
    }

    /// The welcome window reads the history at launch; only opening a file makes the store.
    @Test func recentFilesDoNotMakeTheStore() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "Library.store")
        let history = PlaybackHistory(player: engine.player, storeURL: url)
        #expect(await history.recent(limit: 10).isEmpty)
        await history.forget(movie.playbackPath)
        await history.forgetAll()
        #expect(!FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)))

        let start = await history.start(for: movie)
        try await engine.player.execute(.load, LoadRequest(movie, start: start))
        await history.flush()
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        #expect(await history.recent(limit: 10).map(\.path) == [movie.playbackPath])
    }

    /// Position and duration in seconds, and whether it resumes.
    @Test(arguments: [
        ResumeCase(3, of: 100, resumes: false),
        ResumeCase(5, of: 100, resumes: true),
        ResumeCase(89, of: 100, resumes: true),
        ResumeCase(90, of: 100, resumes: false),
        ResumeCase(5000, of: 5400, resumes: true),
        ResumeCase(5200, of: 5400, resumes: false),
        ResumeCase(60, of: nil, resumes: true),
    ])
    func resumesAwayFromTheEnds(_ test: ResumeCase) {
        let position = MediaTime(seconds: test.position)
        let duration = test.duration.map { MediaTime(seconds: $0) }
        let expected: MediaTime? = test.resumes ? position : nil
        #expect(ResumePolicy.start(at: position, duration: duration) == expected)
    }
}

extension PlaybackHistory {
    func storedPosition(of url: URL) async throws -> MediaTime? {
        await waitForWrites()
        return try await store()?.entry(for: url.playbackPath)?.position
    }
}

struct ResumeCase: Sendable, CustomTestStringConvertible {
    let position: Double
    let duration: Double?
    let resumes: Bool

    init(_ position: Double, of duration: Double?, resumes: Bool) {
        self.position = position
        self.duration = duration
        self.resumes = resumes
    }

    var testDescription: String { "\(position) s of \(duration.map { "\($0) s" } ?? "unknown")" }
}
