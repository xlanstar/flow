public import FlowModuleAPI
public import Foundation

/// `ModuleContext.storage` in a new temporary directory, made on the first `directory()` call.
public struct TemporaryModuleStorage: ModuleStorage {
    /// Not made until `directory()`.
    public let url = FileManager.default.temporaryDirectory.appending(path: "FlowModuleStorage-\(UUID())", directoryHint: .isDirectory)

    public init() {}

    public func directory() throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
