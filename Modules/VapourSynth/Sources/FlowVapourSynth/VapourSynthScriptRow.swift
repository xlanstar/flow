import SwiftUI

/// An imported script, with buttons that open it in the editor and remove it after asking.
struct VapourSynthScriptRow: View {
    let name: String
    let edit: () -> Void
    let remove: () -> Void
    @State private var isConfirming = false

    var body: some View {
        LabeledContent {
            Button(action: edit) {
                Label {
                    Text("Edit", bundle: #bundle)
                } icon: {
                    Image(systemName: "pencil")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(Text("Edit \(name)", bundle: #bundle))
            .accessibilityLabel(Text("Edit \(name)", bundle: #bundle))
            Button(role: .destructive) {
                isConfirming = true
            } label: {
                Label {
                    Text("Remove", bundle: #bundle)
                } icon: {
                    Image(systemName: "minus.circle")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(Text("Remove \(name)", bundle: #bundle))
            .accessibilityLabel(Text("Remove \(name)", bundle: #bundle))
        } label: {
            Text(verbatim: name)
        }
        .confirmationDialog(Text("Remove “\(name)”?", bundle: #bundle), isPresented: $isConfirming) {
            Button(role: .destructive, action: remove) {
                Text("Remove", bundle: #bundle)
            }
        } message: {
            Text("Nodes that use it fail until a script of that name is imported again.", bundle: #bundle)
        }
    }
}
