@testable import FlowUI
import FlowController
import FlowPlayerAPI
import Foundation
import Testing

/// ⌘← ⌘→ open the previous or next media file in the folder, in Finder's name order.
@MainActor
final class FolderPlaylistTests {
    let directory = URL.temporaryDirectory.appending(path: "FlowFolderPlaylistTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory.appending(path: "ep3.mp4"), withIntermediateDirectories: true)
        for name in ["ep1.mp4", "ep2.mov", "ep10.mp4", "ep11.txt", ".ep0.mp4", "song.mp3"] {
            try Data().write(to: directory.appending(path: name))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func neighbor(of name: String, forward: Bool) async -> String? {
        await FolderPlaylist.neighbor(of: directory.appending(path: name), forward: forward)?.lastPathComponent
    }

    @Test func ordersNumbersByValue() async {
        #expect(await neighbor(of: "ep2.mov", forward: true) == "ep10.mp4")
        #expect(await neighbor(of: "ep10.mp4", forward: false) == "ep2.mov")
    }

    @Test func skipsFoldersHiddenAndOtherFiles() async {
        #expect(await neighbor(of: "ep1.mp4", forward: false) == nil)
        #expect(await neighbor(of: "ep10.mp4", forward: true) == "song.mp3")
        #expect(await neighbor(of: "song.mp3", forward: true) == nil)
    }

    @Test func startsFromAFileThatIsNotMedia() async {
        #expect(await neighbor(of: "ep11.txt", forward: false) == "ep10.mp4")
        #expect(await neighbor(of: "ep11.txt", forward: true) == "song.mp3")
    }

    @Test func commandsOpenTheNeighbor() async throws {
        let engine = StubEngine()
        var opened: [String] = []
        try engine.player.makeRegistrar(owner: "app").registerFolderPlaylist(player: engine.player) { opened.append($0.lastPathComponent) }
        try await engine.player.execute(.load, LoadRequest(directory.appending(path: "ep2.mov")))
        try await engine.player.execute(line: "playlist-next")
        try await engine.player.execute(line: "playlist-prev")
        #expect(opened == ["ep10.mp4", "ep1.mp4"])
    }

    /// As `play` and `pause`: succeeding would read as if a file opened.
    @Test(arguments: ["playlist-prev", "playlist-next"])
    func commandsNeedMedia(line: String) async throws {
        let engine = StubEngine()
        var opened: [URL] = []
        try engine.player.makeRegistrar(owner: "app").registerFolderPlaylist(player: engine.player) { opened.append($0) }
        await #expect(throws: PlayerError(.notLoaded)) { try await engine.player.execute(line: line) }
        #expect(opened.isEmpty)
    }

    /// Nothing past the first or last file: the current one keeps playing.
    @Test func commandsDoNothingAtTheEnds() async throws {
        let engine = StubEngine()
        var opened: [URL] = []
        try engine.player.makeRegistrar(owner: "app").registerFolderPlaylist(player: engine.player) { opened.append($0) }
        try await engine.player.execute(.load, LoadRequest(directory.appending(path: "ep1.mp4")))
        try await engine.player.execute(line: "playlist-prev")
        #expect(opened.isEmpty)
    }
}
