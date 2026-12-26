import FlowModuleUI
import SwiftUI

/// The imported files behind a node list's types, folded under its rows: each with its hooks, added to the list, or
/// deleted once confirmed (`NodeFileRemovalDialog`).
struct NodeFilesRow: View {
    let library: NodeFileLibrary
    @State private var isExpanded = false

    var body: some View {
        SelectableRow(isSelected: $isExpanded, isExpandable: true) {
            ForEach(library.files, id: \.nodeType) { file in
                HStack {
                    // File names are not translated.
                    Text(verbatim: file.name)
                    Spacer()
                    HookTags(hooks: file.tags)
                    Button {
                        library.add(file)
                    } label: {
                        Label {
                            Text("Add \(file.name)", bundle: #bundle)
                        } icon: {
                            Image(systemName: "plus")
                        }
                    }
                    .help(Text("Add \(file.name)", bundle: #bundle))
                    Button(role: .destructive) {
                        library.pendingRemoval = file
                    } label: {
                        Label {
                            Text("Delete \(file.name)…", bundle: #bundle)
                        } icon: {
                            Image(systemName: "trash")
                        }
                    }
                    .help(Text("Delete \(file.name)…", bundle: #bundle))
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        } label: {
            Text("User Shaders", bundle: #bundle)
        }
    }
}
