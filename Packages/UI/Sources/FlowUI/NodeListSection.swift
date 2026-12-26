import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// A node list of the Processing page: a row per entry, dragged to reorder, then the add and remove buttons; Delete
/// removes the selected row. Preprocessing holds `render.frame-nodes`; Postprocessing, `render.display-nodes`, also
/// takes dropped files, and lists the imported ones.
struct NodeListSection: View {
    let editor: NodeListEditor
    let catalog: (any ModuleViewCatalog)?
    /// `nil` if no module imports files for the list.
    var library: NodeFileLibrary?

    var body: some View {
        Section {
            Group {
                if library != nil {
                    // On a group, the drop destination applies to each row.
                    Group { rows }
                        .dropDestination(for: URL.self, action: dropped)
                } else {
                    rows
                }
            }
            .disabled(!editor.canEdit)
        } header: {
            switch editor.graph {
            case .frame: Text("Preprocessing", bundle: #bundle)
            case .display: Text("Postprocessing", bundle: #bundle)
            }
        } footer: {
            VStack(alignment: .leading) {
                switch editor.graph {
                case .frame:
                    Text("Each node processes the decoded frames in list order, before they are shown.", bundle: #bundle)
                case .display:
                    Text(
                        "Each node runs at its hook, a fixed step of drawing the picture. List order decides only between nodes at the same hook.",
                        bundle: #bundle
                    )
                }
                if library != nil {
                    Text("Drop .glsl or .metal files here to import them.", bundle: #bundle)
                }
            }
            .foregroundStyle(.secondary)
        }
        .onDeleteCommand(perform: editor.removeSelection)
    }

    @ViewBuilder private var rows: some View {
        ForEach(editor.nodes.indices, id: \.self) { index in
            NodeRow(editor: editor, index: index, tags: library?.file(ofType: editor.typeID(at: index))?.tags ?? [], catalog: catalog)
        }
        .onMove(perform: move)
        if editor.isInvalid {
            NodeProblemLabel(Text(SettingsIssue.invalidValue(NodeListEditor.name(of: editor.graph)).message))
        } else if editor.nodes.isEmpty {
            Text("No nodes", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
        NodeListControls(editor: editor, library: library)
        if let library, !library.files.isEmpty {
            NodeFilesRow(library: library)
        }
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        editor.move(fromOffsets: source, toOffset: destination)
    }

    private func dropped(_ urls: [URL], _: CGPoint) -> Bool {
        guard let library, editor.canEdit else { return false }
        let accepted = urls.filter(library.accepts)
        guard !accepted.isEmpty else { return false }
        library.importFiles(accepted)
        return true
    }
}
