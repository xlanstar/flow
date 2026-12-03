@testable import FlowLibrary
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

struct LibraryStoreTests {
    @Test func updatesPartsOfAnEntry() async throws {
        let store = try LibraryStore.open(at: nil)
        let path = "/movies/a.mkv"
        #expect(try await store.entry(for: path) == nil)

        let first = Date(timeIntervalSince1970: 1000)
        try await store.update(path, at: first, .position(MediaTime(seconds: 61.5), duration: MediaTime(seconds: 5400)))
        #expect(try await store.entry(for: path) == PlaybackEntry(
            path: path, position: MediaTime(seconds: 61.5), duration: MediaTime(seconds: 5400), lastPlayed: first
        ))

        // Overrides and the position change apart.
        let overrides: [String: PropertyValue] = ["audio.volume": .double(40), "video.rotate": .int(90), "audio.mute": .bool(true)]
        let second = Date(timeIntervalSince1970: 2000)
        try await store.update(path, at: second, .overrides(overrides))
        try await store.update(path, at: second, .position(nil, duration: MediaTime(seconds: 5400)))
        #expect(try await store.entry(for: path) == PlaybackEntry(
            path: path, duration: MediaTime(seconds: 5400), overrides: overrides, lastPlayed: second
        ))

        try await store.update(path, .overrides([:]))
        #expect(try await store.entry(for: path)?.overrides == [:])
        #expect(try await store.entry(for: "/movies/b.mkv") == nil)
    }

    /// The store lives at the URL given, its folder made if missing, and outlasts the container.
    @Test func persistsAtTheURL() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "dev.lanstar.flow/Library.store")
        let path = "https://example.com/a.mp4"
        try await LibraryStore.open(at: url).update(path, .position(MediaTime(seconds: 3), duration: nil))
        #expect(FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        #expect(try await LibraryStore.open(at: url).entry(for: path)?.position == MediaTime(seconds: 3))
    }

    @Test func storesOnlySavableValues() throws {
        let overrides: [String: PropertyValue] = [
            "bool": .bool(false), "int": .int(1), "double": .double(1), "list": .array([.string("a")]),
            "null": .null, "time": .time(.zero), "times": .array([.time(.zero)]),
        ]
        #expect(try StoredOverrides.decode(StoredOverrides.encode(overrides)) == [
            "bool": .bool(false), "int": .int(1), "double": .double(1), "list": .array([.string("a")]),
        ])
        #expect(try StoredOverrides.encode([:]).isEmpty)
        #expect(StoredOverrides.decode(Data("{}".utf8)) == [:])
    }

    @Test func defaultURLIsTheAppsSupportFolder() {
        #expect(LibraryStore.defaultURL.path(percentEncoded: false).hasSuffix("/Library/Application Support/dev.lanstar.flow/Library.store"))
    }
}
