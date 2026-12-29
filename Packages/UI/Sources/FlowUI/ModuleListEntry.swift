import FlowPlayerAPI
import FlowSettingsAPI
import Foundation

/// A row of the Modules page: a module of `modules.list`, one Community Modules lists, or both by the same id.
struct ModuleListEntry: Equatable, Identifiable {
    let id: String
    /// `nil` when not installed.
    let module: PlayerModule?
    /// `nil` unless Community Modules lists it.
    let listed: CatalogModule?
    /// Built in, or installed and not uninstalled since: `modules.list` keeps the latter until a restart.
    let isInstalled: Bool

    var name: String { module?.name ?? listed?.name ?? id }
    var isBuiltIn: Bool { module != nil && module?.version == nil }

    /// The version installed, else the one listed; `nil` for a module built in.
    var version: String? {
        if let module { module.version } else { listed?.version }
    }

    /// Where the module came from, if a repository: one installed from a file is not known to be the one listed.
    var repository: URL? {
        guard let module else { return listed?.repository }
        if module.source == PlayerModule.catalogSource { return listed?.repository }
        return module.source.flatMap(ModuleDescription.gitHubRepository)
    }

    /// The version Community Modules lists, unless it is installed; may be older than the one installed.
    var installable: CatalogModule? {
        isInstalled && version == listed?.version ? nil : listed
    }

    /// All of `modules` and `listed`, by name.
    static func entries(modules: [PlayerModule], listed: [CatalogModule], uninstalled: Set<String>) -> [Self] {
        let listedByID = Dictionary(listed.map { ($0.id, $0) }) { first, _ in first }
        let installedIDs = Set(modules.map(\.id))
        let entries = modules.map { module in
            Self(id: module.id, module: module, listed: listedByID[module.id], isInstalled: !uninstalled.contains(module.id))
        } + listed.filter { !installedIDs.contains($0.id) }.map { Self(id: $0.id, module: nil, listed: $0, isInstalled: false) }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
