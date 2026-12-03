import FlowPlayerAPI
public import Foundation

/// Files only this module keeps, e.g. imported scripts (docs/architecture/modules.md#module-api). Settings are savable
/// properties instead, kept in `settings.json`.
public protocol ModuleStorage: Sendable {
    /// The module's own directory, made on the first call, so a module that never stores files touches no disk.
    func directory() throws -> URL
}

extension ModuleContext {
    /// The module's files; `.unavailable` where the host keeps none.
    public var storage: any ModuleStorage {
        get throws(RegistrationError) { try registry((any ModuleStorage).self) }
    }
}
