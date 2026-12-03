import FlowModuleUI
import SwiftUI

/// The Preprocessing section: a row per entry of `render.frame-nodes`, dragged to reorder, then the add and remove
/// buttons; Delete removes the selected row.
struct FrameNodesSection: View {
    let editor: FrameNodeEditor
    let catalog: (any ModuleViewCatalog)?

    var body: some View {
        Section {
            ForEach(editor.nodes.indices, id: \.self) { index in
                FrameNodeRow(editor: editor, index: index, catalog: catalog)
            }
            .onMove(perform: move)
            if editor.nodes.isEmpty {
                Text("No nodes", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
            FrameNodeListControls(editor: editor)
        } header: {
            Text("Preprocessing", bundle: #bundle)
        } footer: {
            Text("Each node processes the decoded frames in list order, before they are shown.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
        .onDeleteCommand(perform: editor.removeSelection)
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        editor.move(fromOffsets: source, toOffset: destination)
    }
}
