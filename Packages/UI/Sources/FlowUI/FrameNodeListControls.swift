import FlowPlayerAPI
import SwiftUI

/// Under the Preprocessing rows: + lists the node types by runtime, − removes the selected row.
struct FrameNodeListControls: View {
    let editor: FrameNodeEditor

    var body: some View {
        HStack {
            Menu {
                // Runtime ids are not translated, as component ids (docs/architecture/player-api.md#本地化).
                ForEach(editor.typesByRuntime, id: \.runtime) { group in
                    Section {
                        ForEach(group.types, id: \.id) { type in
                            Button {
                                editor.add(type)
                            } label: {
                                Text(type.title)
                            }
                        }
                    } header: {
                        Text(verbatim: group.runtime)
                    }
                }
            } label: {
                Label {
                    Text("Add Node", bundle: #bundle)
                } icon: {
                    Image(systemName: "plus")
                }
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("Add Node", bundle: #bundle))
            Button(action: editor.removeSelection) {
                Label {
                    Text("Remove Node", bundle: #bundle)
                } icon: {
                    Image(systemName: "minus")
                }
            }
            .help(Text("Remove Node", bundle: #bundle))
            .disabled(editor.selection == nil)
            Spacer()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}
