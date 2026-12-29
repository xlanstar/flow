import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules page: the search, Filter, and Add atop; a restart while a module waits for one; the modules installed and
/// those of Community Modules in one list; the check for updates (docs/architecture/modules.md#installation); then the modules'
/// settings panels (`UIPlacement.settingsPanel`), one section each; a panel revoked with its module goes away
/// (docs/architecture/modules.md#module-ui).
struct ModulesSettingsPane: View {
    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    /// `nil` without a `ModuleInstaller`: only the modules built in, and nothing to drop.
    let install: ModuleInstallModel?
    let restart: (@MainActor () -> Void)?
    @State private var filter = ModuleFilter()

    var body: some View {
        Form {
            if model.needsRestart, let restart {
                RestartSection(restart: restart)
            }
            ModuleListSection(model: model, install: install, filter: $filter)
            if let install {
                ModuleUpdatesSection(install: install)
            }
            if let catalog {
                ForEach(catalog.views(at: .settingsPanel)) { panel in
                    Section {
                        panel.makeView()
                    } header: {
                        Text(verbatim: panel.title)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaBar(edge: .top) {
            ModuleListControls(filter: $filter, install: install)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
        }
        .task { await install?.loadCatalog() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let install, let file = urls.first(where: ModuleInstallModel.isModuleFile) else { return false }
            install.prepare(file)
            return true
        }
        .modifier(ModuleInstallPresentation(install: install, name: model.moduleName))
    }
}
