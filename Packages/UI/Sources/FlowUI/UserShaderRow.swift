import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// A user shader; selected, its first entry's parameters show under it, or without any it highlights (`SelectableRow`).
/// A checked one moves up and down through VoiceOver and the context menu too.
struct UserShaderRow: View {
    @Bindable var editor: UserShaderEditor
    let row: UserShaderEditor.Row

    var body: some View {
        let parameters = row.file?.parameters ?? []
        SelectableRow(isSelected: $editor[isSelected: row.type], isExpandable: !parameters.isEmpty) {
            ForEach(parameters, id: \.name) { parameter in
                UserShaderParameterControl(editor: editor, type: row.type, parameter: parameter)
            }
        } label: {
            UserShaderRowLabel(editor: editor, row: row)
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
        if editor.canMove(row.type, by: -1) {
            Button {
                editor.move(row.type, by: -1)
            } label: {
                Text("Move Up", bundle: #bundle)
            }
        }
    }

    @ViewBuilder private var moveDown: some View {
        if editor.canMove(row.type, by: 1) {
            Button {
                editor.move(row.type, by: 1)
            } label: {
                Text("Move Down", bundle: #bundle)
            }
        }
    }

    private var remove: some View {
        Button(role: .destructive) {
            editor.pendingRemoval = row.type
        } label: {
            Text("Remove…", bundle: #bundle)
        }
    }
}
