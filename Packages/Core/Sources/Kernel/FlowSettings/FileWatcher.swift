import Dispatch
import Foundation

/// Calls `onChange` on its own queue shortly after files in a directory change: written in place, replaced by a rename
/// (as most editors save), created, or deleted. Several events in a row produce one call.
// All mutable state is touched on `queue` only, hence `@unchecked Sendable`.
final class FileWatcher: @unchecked Sendable {
    private let directory: URL
    private let names: [String]
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "Flow.Settings", qos: .utility)
    private var directorySource: (any DispatchSourceFileSystemObject)?
    private var fileSources: [any DispatchSourceFileSystemObject] = []
    private var generation = 0

    /// Editors write a file in several steps; one read after they settle sees the whole file.
    private static let settleDelay = DispatchTimeInterval.milliseconds(50)

    init(directory: URL, names: [String], onChange: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.names = names
        self.onChange = onChange
    }

    func start() {
        queue.sync {
            guard directorySource == nil else { return }
            // The directory lists renames and new files; a file's own source sees writes in place.
            directorySource = source(for: directory, events: .write)
            watchFiles()
        }
    }

    func stop() {
        queue.sync {
            directorySource?.cancel()
            directorySource = nil
            fileSources.forEach { $0.cancel() }
            fileSources = []
            generation += 1
        }
    }

    /// Calls `onChange` as after a change, e.g. when its last read was stale.
    func readAgain() {
        queue.async { [weak self] in self?.changed() }
    }

    /// Reopens the files: after a rename or delete, the old descriptors point to files that no longer have the names.
    private func watchFiles() {
        fileSources.forEach { $0.cancel() }
        fileSources = names.compactMap { source(for: directory.appending(path: $0), events: [.write, .extend, .delete, .rename]) }
    }

    private func source(for url: URL, events: DispatchSource.FileSystemEvent) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in self?.changed() }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        return source
    }

    private func changed() {
        generation += 1
        let generation = generation
        queue.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in
            guard let self, generation == self.generation else { return }
            watchFiles()
            onChange()
        }
    }
}
