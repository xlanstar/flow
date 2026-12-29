@testable import FlowLibrary
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

/// docs/settings.md#playback-history: each file remembers its adjustments and gets them back when it loads.
@MainActor
struct FileOverrideTests {
    let engine = StubEngine()
    let history: PlaybackHistory
    let movie = URL(filePath: "/movies/a.mkv")
    let other = URL(filePath: "/movies/b.mkv")

    init() {
        let player = engine.player
        history = PlaybackHistory(player: player, storeURL: nil) { player.replaceFileOverrides($0) }
    }

    private func open(_ url: URL) async throws {
        let start = await history.start(for: url)
        try await engine.player.execute(.load, LoadRequest(url, start: start))
    }

    private func overrides(of url: URL) async throws -> [String: PropertyValue]? {
        await history.waitForWrites()
        return try await history.store()?.entry(for: url.playbackPath)?.overrides
    }

    @Test func aFileGetsItsAdjustmentsBack() async throws {
        let player = engine.player
        try await open(movie)
        try player.set(.audioVolume, to: 40)
        try player.set(.videoBrightness, to: 10)
        // Not remembered: about the app, not the file.
        try player.set(.windowThumbnails, to: false)
        #expect(try await overrides(of: movie) == ["audio.volume": .double(40), "video.brightness": .int(10)])

        // Another file: adjustments carried over from the previous file stay.
        try await open(other)
        #expect(player.value(of: .audioVolume) == 40)
        try player.set(.audioVolume, to: 80)
        try player.set(.videoBrightness, to: 0)

        // Back: what the file remembers wins over what the other file left.
        try await open(movie)
        #expect(player.value(of: .audioVolume) == 40)
        #expect(player.value(of: .videoBrightness) == 10)
        #expect(try await overrides(of: other) == ["audio.volume": .double(80)])
    }

    @Test func adjustingBackToTheSettingForgetsIt() async throws {
        let player = engine.player
        try await open(movie)
        try player.set(.playbackRate, to: 1.5)
        #expect(try await overrides(of: movie) == ["playback.rate": .double(1.5)])
        try player.set(.playbackRate, to: 1)
        #expect(try await overrides(of: movie) == [:])
    }

    @Test func applyingRemembersNothing() async throws {
        let player = engine.player
        try await open(movie)
        try player.set(.audioMute, to: true)
        try await open(other)
        try await open(movie)
        try await open(other)
        // Loading `other` cleared `movie`'s overrides, which turned `audio.mute` back off; `other` remembers nothing.
        #expect(!player.value(of: .audioMute))
        #expect(try await overrides(of: other) == [:])
    }

    /// Loaded without `start(for:)`, e.g. by MCP: the file's adjustments come once read.
    @Test func otherLoadsGetTheAdjustmentsToo() async throws {
        let player = engine.player
        try await open(movie)
        try player.set(.subScale, to: 1.5)
        try await open(other)
        try player.set(.subScale, to: 1)
        try await player.execute(.load, LoadRequest(movie))
        #expect(player.value(of: .subScale) == 1)
        #expect(await waitUntil { player.value(of: .subScale) == 1.5 })
    }

    @Test func stoppingClearsTheOverrides() async throws {
        let player = engine.player
        try await open(movie)
        try player.set(.audioVolume, to: 40)
        try await open(other)
        try await open(movie)
        #expect(player.value(of: .audioVolume) == 40)
        try await player.execute(.stop)
        #expect(player.value(of: .audioVolume) == 100)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}
