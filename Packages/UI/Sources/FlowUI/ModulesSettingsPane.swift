import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules page: a restart while a module waits for one, a switch per module of `modules.list`, written to
/// `modules.disabled` in settings.json, then Community Modules and installing third-party modules
/// (docs/architecture/modules.md#安裝), then the modules' settings panels (`UIPlacement.settingsPanel`), one section
/// each; a panel revoked with its module goes away (docs/architecture/modules.md#module-ui).
struct ModulesSettingsPane: View {
    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    /// `nil` without a `ModuleInstaller`: no install section, and nothing to drop.
    let install: ModuleInstallModel?
    let restart: (@MainActor () -> Void)?

    var body: some View {
        Form {
            if model.needsRestart, let restart {
                RestartSection(restart: restart)
            }
            Section {
                ForEach(model.player.value(of: .modulesList), id: \.id) { module in
                    ModuleRow(model: model, install: install, module: module)
                }
            } footer: {
                Text("A module turned off stops at once; the video playing switches to other modules right away.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
            if let install {
                CommunityModulesSection(install: install, modules: model.player.value(of: .modulesList))
                ModuleInstallSection(install: install)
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
        .task { await install?.loadCatalog() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let install, let file = urls.first(where: ModuleInstallModel.isModuleFile) else { return false }
            install.prepare(file)
            return true
        }
        .modifier(ModuleInstallPresentation(install: install, name: model.moduleName))
    }
}
