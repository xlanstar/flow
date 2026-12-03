@testable import FlowSettings
import Foundation
import Synchronization
import Testing

struct FileWatcherTests {
    /// `SettingsFile` asks for another read after dropping a stale one, without any file changing.
    @Test func readAgainCallsOnChange() async throws {
        let directory = URL.temporaryDirectory.appending(path: "FlowFileWatcherTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Atomic<Int>(0)
        let watcher = FileWatcher(directory: directory, names: ["settings.json"]) { calls.add(1, ordering: .relaxed) }
        watcher.start()
        defer { watcher.stop() }
        watcher.readAgain()
        // Fails after 3 s.
        for _ in 0..<300 where calls.load(ordering: .relaxed) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(calls.load(ordering: .relaxed) == 1)
    }
}
