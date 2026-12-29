import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// The Processing page: the node lists of the Frame Graph (`render.frame-nodes`) and the Display Graph
/// (`render.display-nodes`), written to settings.json, and what runs on the current video (docs/settings.md#settings-window).
struct ProcessingSettingsPane: View {
    let model: SettingsModel
    let catalog: (any ModuleViewCatalog)?
    @State private var frameNodes: NodeListEditor
    @State private var displayNodes: NodeListEditor
    @State private var library: NodeFileLibrary
    @State private var pipeline = ProcessingPipeline()

    init(model: SettingsModel, catalog: (any ModuleViewCatalog)?) {
        self.model = model
        self.catalog = catalog
        let displayNodes = NodeListEditor(model: model, graph: .display)
        _frameNodes = State(initialValue: NodeListEditor(model: model, graph: .frame))
        _displayNodes = State(initialValue: displayNodes)
        _library = State(initialValue: NodeFileLibrary(editor: displayNodes) { [catalog] in
            catalog?.fileLists.first
        })
    }

    /// Modules offer node types or import files as them, or entries wait for a module that does; otherwise the page does
    /// not show.
    static func isOffered(model: SettingsModel, catalog: (any ModuleViewCatalog)?) -> Bool {
        catalog?.fileLists.isEmpty == false
            || NodeListEditor(model: model, graph: .frame).isOffered || NodeListEditor(model: model, graph: .display).isOffered
    }

    var body: some View {
        let importsFiles = library.list != nil
        SettingsFileForm(model: model) {
            if frameNodes.isOffered {
                NodeListSection(editor: frameNodes, catalog: catalog)
            }
            if importsFiles || displayNodes.isOffered {
                NodeListSection(editor: displayNodes, catalog: catalog, library: importsFiles ? library : nil)
            }
        } unaffected: {
            ProcessingPipelineSection(pipeline: pipeline)
        }
        .modifier(NodeFileRemovalDialog(library: library))
        // Again once the module returns, e.g. turned back on.
        .onChange(of: importsFiles, initial: true, library.reload)
        // A file parsed off the main actor, e.g. one written in the Finder, registers its type again with its `//!PARAM`s.
        .onChange(of: model.player.value(of: .renderNodeTypes), library.reload)
        // Only while the page shows: hidden, it reads nothing.
        .task { await poll() }
    }

    /// Reads `PlayerAPI.statistics` once per `PlayerDesign.statisticsInterval`; an unchanged read, as while paused,
    /// redraws nothing.
    private func poll() async {
        do {
            while true {
                let next = ProcessingPipeline(model.player.statistics)
                if next != pipeline { pipeline = next }
                frameNodes.update(statistics: next.frameEntries)
                displayNodes.update(statistics: next.displayEntries)
                try await Task.sleep(for: PlayerDesign.statisticsInterval)
            }
        } catch {
            // Cancelled: the page hid.
        }
    }
}
