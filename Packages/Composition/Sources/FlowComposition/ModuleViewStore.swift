import FlowModuleUI
import FlowPlayerAPI
import Observation
import SwiftUI

/// The views, file importers, and file lists modules register through `ModuleContext.ui` (docs/architecture/modules.md#module-ui),
/// made by `FlowPlayer` and handed to frontends as a `ModuleViewCatalog`.
@MainActor
@Observable
final class ModuleViewStore: ModuleViewCatalog {
    private(set) var views: [ModuleView] = []
    /// Wrapped to call `nodeFilesChanged()` after each import.
    var fileImporters: [NodeFileImporter] { importers.map(\.importer) }
    private var importers: [(module: String, importer: NodeFileImporter)] = []
    var fileLists: [ModuleFileList] { lists.map(\.list) }
    private var lists: [(module: String, list: ModuleFileList)] = []
    /// Refreshes `render.node-types`; set by `FlowPlayer` once its session exists.
    @ObservationIgnored var publishNodeTypes: @MainActor () -> Void = {}
    /// Module ids, most preferred first; unlisted modules rank last.
    private let order: @MainActor () -> [String]

    /// Views follow `order`, then registration order, so a re-enabled module's views return to their place, as its
    /// components do (docs/architecture/modules.md#module-api).
    init(order: @escaping @MainActor () -> [String]) {
        self.order = order
    }

    /// One module's `UIRegistry`; revoking it removes its views, importers, and file lists.
    func makeRegistrar(owner: String) -> UIRegistrar {
        UIRegistrar(owner: owner, store: self)
    }

    fileprivate func add(_ view: ModuleView) throws(RegistrationError) {
        guard !views.contains(where: { $0.id == view.id }) else { throw .duplicate(view.id) }
        let order = order()
        func rank(_ module: String) -> Int { order.firstIndex(of: module) ?? order.count }
        let index = views.firstIndex { rank($0.module) > rank(view.module) } ?? views.endIndex
        views.insert(view, at: index)
    }

    fileprivate func add(_ importer: NodeFileImporter, owner: String) throws(RegistrationError) {
        guard fileImporter(nodeType: importer.nodeType, parameter: importer.parameter) == nil else {
            throw .duplicate(importer.nodeType + "." + importer.parameter)
        }
        let wrapped = NodeFileImporter(nodeType: importer.nodeType, parameter: importer.parameter) { [weak self] url in
            let name = try importer.importFile(url)
            self?.nodeFilesChanged()
            return name
        }
        importers.append((owner, wrapped))
    }

    fileprivate func add(_ list: ModuleFileList, owner: String) throws(RegistrationError) {
        guard fileList(property: list.property) == nil else { throw .duplicate(list.property) }
        lists.append((owner, list))
    }

    func nodeFilesChanged() {
        publishNodeTypes()
    }

    fileprivate func removeAll(ownedBy owner: String) {
        views.removeAll { $0.module == owner }
        importers.removeAll { $0.module == owner }
        lists.removeAll { $0.module == owner }
    }
}

@MainActor
final class UIRegistrar: UIRegistry {
    private let owner: String
    private weak var store: ModuleViewStore?
    private var isRevoked = false

    fileprivate init(owner: String, store: ModuleViewStore) {
        self.owner = owner
        self.store = store
    }

    func register(_ placement: UIPlacement, name: String, title: String, view: @escaping @MainActor () -> AnyView) throws(RegistrationError) {
        guard !isRevoked, let store else { throw .revoked }
        try store.add(ModuleView(module: owner, name: name, placement: placement, title: title, make: view))
    }

    func register(_ importer: NodeFileImporter) throws(RegistrationError) {
        guard !isRevoked, let store else { throw .revoked }
        try store.add(importer, owner: owner)
    }

    func register(_ list: ModuleFileList) throws(RegistrationError) {
        guard !isRevoked, let store else { throw .revoked }
        try store.add(list, owner: owner)
    }

    func revoke() {
        guard !isRevoked else { return }
        isRevoked = true
        store?.removeAll(ownedBy: owner)
    }
}
