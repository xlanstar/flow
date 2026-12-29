import Darwin
import FlowDiagnostics
import FlowModuleFormat
import Foundation
import os

/// `Installed Modules/.loading`: the id of the module being loaded or activated and the process loading it, so the next
/// launch can tell which one crashed Flow (docs/architecture/modules.md#recovery).
package struct LoadingRecord: Sendable {
    let url: URL

    init(directory: URL) {
        url = directory.appending(path: ".loading", directoryHint: .notDirectory)
    }

    /// Writes `id` and this process's id, synced to disk before the module's code runs.
    func begin(_ id: String) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let file = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
            guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(file) }
            let bytes = Array("\(id)\n\(getpid())".utf8)
            guard write(file, bytes, bytes.count) == bytes.count, fsync(file) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            FlowLog.modules.failure(.error, "recording the load of \(id)", error)
        }
    }

    func end() {
        try? FileManager.default.removeItem(at: url)
    }

    /// The id a run that ended while loading left, removed; `nil` if none, or not a module id. One another Flow running
    /// now is loading stays.
    func take() -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count == 2, let pid = pid_t(lines[1]), Self.isRunning(pid) { return nil }
        end()
        guard let id = lines.first.map(String.init), (try? ModuleManifest.checkID(id)) != nil else { return nil }
        return id
    }

    /// Another process with `pid` exists; this one only reused the number of the run that wrote the record.
    static func isRunning(_ pid: pid_t) -> Bool {
        pid != getpid() && (kill(pid, 0) == 0 || errno == EPERM)
    }
}
