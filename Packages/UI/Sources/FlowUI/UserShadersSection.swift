import SwiftUI

/// The User Shaders section: a row per imported shader, dragged to reorder, then Import… and the remove button; files
/// dropped on it are imported. Delete removes the selected shader, once confirmed (`UserShaderRemovalDialog`).
struct UserShadersSection: View {
    let editor: UserShaderEditor

    var body: some View {
        Section {
            // On a group, the drop destination applies to each row.
            Group {
                ForEach(editor.rows, id: \.name) { row in
                    UserShaderRow(editor: editor, row: row)
                        .moveDisabled(!row.isChecked)
                }
                .onMove(perform: move)
                if editor.rows.isEmpty {
                    Text("No shaders", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
                UserShaderListControls(editor: editor)
            }
            .dropDestination(for: URL.self, action: dropped)
        } header: {
            Text("User Shaders", bundle: #bundle)
        } footer: {
            VStack(alignment: .leading) {
                Text(
                    "Checked shaders run in list order at the hooks they name. Parameters of the same name are shared by every shader that has them.",
                    bundle: #bundle
                )
                Text("Drop .glsl or .metal files here to import them.", bundle: #bundle)
            }
            .foregroundStyle(.secondary)
        }
        .onDeleteCommand(perform: editor.removeSelection)
    }

    private func move(_ source: IndexSet, _ destination: Int) {
        editor.move(fromOffsets: source, toOffset: destination)
    }

    private func dropped(_ urls: [URL], _: CGPoint) -> Bool {
        let accepted = urls.filter(editor.accepts)
        guard !accepted.isEmpty else { return false }
        editor.importFiles(accepted)
        return true
    }
}

/// Asks before `UserShaderEditor.pendingRemoval` is removed. On the form, not the section: a section hands its modifiers
/// to each row, and dialogs sharing one binding show none.
struct UserShaderRemovalDialog: ViewModifier {
    @Bindable var editor: UserShaderEditor

    func body(content: Content) -> some View {
        content.confirmationDialog(
            Text("Remove \(editor.pendingRemoval ?? "")?", bundle: #bundle),
            isPresented: $editor.isConfirmingRemoval,
            presenting: editor.pendingRemoval
        ) { name in
            Button(role: .destructive) {
                editor.remove(name)
            } label: {
                Text("Remove", bundle: #bundle)
            }
        } message: { name in
            if editor.isImported(name) {
                Text("The imported file is deleted.", bundle: #bundle)
            }
        }
    }
}
