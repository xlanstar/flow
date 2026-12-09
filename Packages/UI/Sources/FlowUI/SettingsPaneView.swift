import FlowModuleUI
import SwiftUI

/// The page picked in the settings window's sidebar, titled in the toolbar.
struct SettingsPaneView: View {
    let model: SettingsModel
    let pane: SettingsPane
    let catalog: (any ModuleViewCatalog)?
    let moduleInstall: ModuleInstallModel?
    let restart: (@MainActor () -> Void)?

    var body: some View {
        Group {
            switch pane {
            case .general:
                GeneralSettingsPane(model: model)
            case .interface:
                InterfaceSettingsPane(model: model)
            case .video:
                VideoSettingsPane(model: model)
            case .processing:
                ProcessingSettingsPane(model: model, catalog: catalog)
            case .audio:
                AudioSettingsPane(model: model)
            case .subtitles:
                SubtitlesSettingsPane(model: model)
            case .shortcuts:
                ShortcutsSettingsPane(model: model)
            case .mcp:
                MCPSettingsPane(model: model)
            case .modules:
                ModulesSettingsPane(model: model, catalog: catalog, install: moduleInstall, restart: restart)
            case .module(let id):
                // Gone with its module: `SettingsView` then picks General.
                if let view = catalog?.views(at: .tab).first(where: { $0.id == id }) {
                    view.makeView()
                }
            }
        }
        .navigationTitle(pane.title(in: catalog))
        .environment(\.saveSetting, model.saveSetting)
        .environment(\.nodeFilesChanged, catalog.map { catalog in NodeFilesChangedAction { [weak catalog] in catalog?.nodeFilesChanged() } })
    }
}
