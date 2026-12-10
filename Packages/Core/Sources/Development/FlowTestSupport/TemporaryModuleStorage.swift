public import FlowModuleAPI
public import Foundation
import Synchronization

/// `ModuleContext.storage` in a new temporary directory, made on the first `directory()` call and removed once the
/// storage is released or the process exits.
public final class TemporaryModuleStorage: ModuleStorage {
    /// Not made until `directory()`.
    public let url: URL

    /// - Parameter parent: Where the directory goes, e.g. one a parent process removes should this one be killed.
    public init(in parent: URL = FileManager.default.temporaryDirectory) {
        url = parent.appending(path: "FlowModuleStorage-\(UUID())", directoryHint: .isDirectory)
    }

    deinit {
        Self.made.withLock { _ = $0.remove(url) }
        try? FileManager.default.removeItem(at: url)
    }

    public func directory() throws -> URL {
        Self.removesAtExit
        Self.made.withLock { _ = $0.insert(url) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Directories made and not yet released: a host may hold a storage to the end, as FlowExternal's for a loaded image.
    private static let made = Mutex<Set<URL>>([])

    private static let removesAtExit: Void = {
        atexit {
            for url in TemporaryModuleStorage.made.withLock({ $0 }) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }()
}
