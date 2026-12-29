import Darwin
import FlowDiagnostics
import Foundation
import os

/// `Installed Modules/.launches/<pid>`: one per run from launch until it has run `window` or quits, holding how many
/// runs in a row before it crashed that soon (docs/architecture/modules.md#recovery).
struct LaunchRecord: Sendable {
    /// How long after launch a crash counts.
    static let window = Duration.seconds(10)

    let directory: URL

    init(installed: URL) {
        directory = installed.appending(path: ".launches", directoryHint: .isDirectory)
    }

    /// Records this run; returns how many runs in a row before it crashed within `window`. Records nothing without
    /// `Installed Modules/`: with no module installed, safe mode would change nothing. Another Flow running now is not
    /// counted, and its record stays.
    func begin() -> Int {
        guard FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().path(percentEncoded: false)) else { return 0 }
        var crashes = 0
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let pid = pid_t(entry.lastPathComponent)
            if let pid, LoadingRecord.isRunning(pid) { continue }
            if pid != nil, let before = (try? String(contentsOf: entry, encoding: .utf8)).flatMap({ Int($0) }) {
                crashes = max(crashes, before + 1)
            }
            try? FileManager.default.removeItem(at: entry)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(String(crashes).utf8).write(to: url)
        } catch {
            FlowLog.modules.failure(.error, "recording the launch", error)
        }
        return crashes
    }

    /// This run has lasted `window`, or is quitting.
    func end() {
        try? FileManager.default.removeItem(at: url)
    }

    private var url: URL {
        directory.appending(path: String(getpid()), directoryHint: .notDirectory)
    }
}
