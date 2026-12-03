import FlowComponents
public import FlowModuleAPI
public import Foundation

/// `ModuleContext.storage` as a directory per module id under `root` (docs/architecture/modules.md#module-api). The
/// default APFS volume ignores case, so ids that differ only in case share one.
public struct ModuleDirectoryStorage: ModuleStorage {
    public let root: URL
    public let moduleID: String

    public init(root: URL, moduleID: String) {
        self.root = root
        self.moduleID = moduleID
    }

    /// Gives each module the storage for its id under `root`, for `ModuleHost.init(registries:)`.
    public static func provider(root: URL) -> RegistryProvider {
        { registrar in ModuleDirectoryStorage(root: root, moduleID: registrar.owner.id) }
    }

    /// `root/<moduleID>`, made with `root` on the first call. Throws for an id that is not one path component, which
    /// would reach outside it.
    public func directory() throws -> URL {
        guard !moduleID.isEmpty, moduleID != ".", moduleID != "..", !moduleID.contains("/") else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: moduleID])
        }
        let directory = root.appending(path: moduleID, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
