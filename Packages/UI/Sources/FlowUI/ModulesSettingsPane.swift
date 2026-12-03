import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules pane: a restart while a module waits for one, a switch per module of `modules.list`, written to
/// `modules.disabled` in settings.json, then the
/// modules' settings panels (`UIPlacement.settingsPanel`), one section each; a panel revoked with its module goes away
/// (docs/architecture/modules.md#module-ui).
struct ModulesSettingsPane: View {
    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    let restart: (@MainActor () -> Void)?

    var body: some View {
        Form {
            if model.needsRestart, let restart {
                RestartSection(restart: restart)
            }
            Section {
                ForEach(model.player.value(of: .modulesList), id: \.id) { module in
                    ModuleRow(model: model, module: module)
                }
            } footer: {
                Text("A module turned off stops at once; the video playing switches to other modules right away.", bundle: #bundle)
                    .foregroundStyle(.secondary)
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
    }
}
