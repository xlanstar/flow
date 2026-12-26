import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// An entry of a node list; selected, its parameters show under it, or without any it highlights
/// (`SelectableRow`). Moves up and down through VoiceOver and the context menu too.
struct NodeRow: View {
    @Bindable var editor: NodeListEditor
    let index: Int
    /// Of the imported file behind its type, e.g. a shader's `//!HOOK`s.
    let tags: [String]
    let catalog: (any ModuleViewCatalog)?

    var body: some View {
        let type = editor.type(at: index)
        let parameters = type?.parameters ?? []
        SelectableRow(isSelected: $editor[isSelected: index], isExpandable: !parameters.isEmpty) {
            ForEach(parameters, id: \.name) { parameter in
                NodeParameterControl(editor: editor, index: index, parameter: parameter, catalog: catalog)
            }
            .padding(.leading, PlayerDesign.nodeParameterInset)
        } label: {
            NodeRowLabel(editor: editor, index: index, type: type, tags: tags)
        }
        .contextMenu {
            moveUp
            moveDown
            remove
        }
        .accessibilityActions {
            moveUp
            moveDown
            remove
        }
    }

    @ViewBuilder private var moveUp: some View {
        if editor.canMove(at: index, by: -1) {
            Button {
                editor.move(at: index, by: -1)
            } label: {
                Text("Move Up", bundle: #bundle)
            }
        }
    }

    @ViewBuilder private var moveDown: some View {
        if editor.canMove(at: index, by: 1) {
            Button {
                editor.move(at: index, by: 1)
            } label: {
                Text("Move Down", bundle: #bundle)
            }
        }
    }

    private var remove: some View {
        Button(role: .destructive) {
            editor.remove(at: index)
        } label: {
            Text("Remove", bundle: #bundle)
        }
    }
}
