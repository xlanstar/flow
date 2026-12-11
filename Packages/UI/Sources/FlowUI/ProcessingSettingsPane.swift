import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// The Processing page: the Frame Graph's nodes (`render.frame-nodes`) and the user shaders (`render.display-nodes`),
/// written to settings.json, and what runs on the current video; shown while modules offer Frame Graph node types or
/// user shaders (docs/settings.md#設定視窗).
struct ProcessingSettingsPane: View {
    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    @State private var editor: FrameNodeEditor
    @State private var userShaders: UserShaderEditor
    @State private var pipeline = ProcessingPipeline()

    init(model: SettingsModel, catalog: (any ModuleViewCatalog)?) {
        self.model = model
        self.catalog = catalog
        _editor = State(initialValue: FrameNodeEditor(model: model))
        _userShaders = State(initialValue: UserShaderEditor(model: model) { [catalog] in
            catalog?.fileLists.first
        })
    }

    var body: some View {
        let offersUserShaders = userShaders.list != nil
        SettingsFileForm(model: model) {
            if !editor.frameTypes.isEmpty {
                FrameNodesSection(editor: editor, catalog: catalog)
            }
            if offersUserShaders {
                UserShadersSection(editor: userShaders)
            }
        } unaffected: {
            if !editor.frameTypes.isEmpty || offersUserShaders {
                ProcessingPipelineSection(pipeline: pipeline)
            }
        }
        .modifier(UserShaderRemovalDialog(editor: userShaders))
        // Again once the module returns, e.g. turned back on.
        .onChange(of: offersUserShaders, initial: true, userShaders.reload)
        // A file parsed off the main actor, e.g. one written in the Finder, registers its type again with its `//!PARAM`s.
        .onChange(of: model.player.value(of: .renderNodeTypes), userShaders.reload)
        // Only while the page shows: hidden, it reads nothing.
        .task { await poll() }
    }

    /// Reads `PlayerAPI.statistics` once per `PlayerDesign.statisticsInterval`; an unchanged read, as while paused,
    /// redraws nothing.
    private func poll() async {
        do {
            while true {
                let next = ProcessingPipeline(model.player.statistics) { editor[isBypassed: $0] }
                if next != pipeline { pipeline = next }
                if next.frameNodes != editor.statistics { editor.statistics = next.frameNodes }
                userShaders.update(statistics: next.displayEntries)
                try await Task.sleep(for: PlayerDesign.statisticsInterval)
            }
        } catch {
            // Cancelled: the page hid.
        }
    }
}
