import FlowModuleUI
import SwiftUI

/// Asks before `NodeFileLibrary.pendingRemoval` is deleted. On the form, not the section: a section hands its modifiers
/// to each row, and dialogs sharing one binding show none.
struct NodeFileRemovalDialog: ViewModifier {
    @Bindable var library: NodeFileLibrary

    func body(content: Content) -> some View {
        content.confirmationDialog(
            Text("Delete “\(library.pendingRemoval?.name ?? "")”?", bundle: #bundle),
            isPresented: $library.isConfirmingRemoval,
            presenting: library.pendingRemoval
        ) { file in
            Button(role: .destructive) {
                library.remove(file)
            } label: {
                Text("Delete", bundle: #bundle)
            }
        } message: { _ in
            Text("The imported file is deleted, and its nodes leave the list.", bundle: #bundle)
        }
    }
}
