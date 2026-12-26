import AppKit
import FlowModuleUI
import FlowPlayerAPI
import SwiftUI
import UniformTypeIdentifiers

/// Under a node list's rows: + lists the node types by module, − removes the selected row; where a module imports files
/// as node types, Import… opens them and Show in Finder opens their folder.
struct NodeListControls: View {
    let editor: NodeListEditor
    /// `nil` if no module imports files for the list.
    let library: NodeFileLibrary?
    @State private var isImporting = false

    var body: some View {
        let addableTypes = editor.addableTypes
        HStack {
            Menu {
                // Modules' names are not translated.
                ForEach(addableTypes, id: \.source) { group in
                    Section {
                        ForEach(group.types, id: \.id) { type in
                            Button {
                                editor.add(type)
                            } label: {
                                Text(type.title)
                            }
                        }
                    } header: {
                        Text(verbatim: group.source)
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
            .disabled(addableTypes.isEmpty)
            Button(action: editor.removeSelection) {
                Label {
                    Text("Remove Node", bundle: #bundle)
                } icon: {
                    Image(systemName: "minus")
                }
            }
            .help(Text("Remove Node", bundle: #bundle))
            .disabled(editor.selection == nil)
            if library != nil {
                Button(action: showImporter) {
                    Text("Import…", bundle: #bundle)
                }
                .accessibilityLabel(Text("Import Shaders…", bundle: #bundle))
                // Voice Control also takes the visible title.
                .accessibilityInputLabels([Text("Import…", bundle: #bundle), Text("Import Shaders…", bundle: #bundle)])
            }
            Spacer()
            if library?.list?.hasDirectory == true {
                Button(action: showInFinder) {
                    Text("Show in Finder", bundle: #bundle)
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: contentTypes, allowsMultipleSelection: true, onCompletion: imported)
    }

    private var contentTypes: [UTType] {
        let types = library?.list?.fileExtensions.compactMap { UTType(filenameExtension: $0) } ?? []
        return types.isEmpty ? [.item] : types
    }

    private func showImporter() {
        isImporting = true
    }

    private func imported(_ result: Result<[URL], any Error>) {
        guard case .success(let urls) = result else { return }
        library?.importFiles(urls)
    }

    private func showInFinder() {
        guard let target = library?.finderTarget() else { return }
        if target.isFile {
            NSWorkspace.shared.activateFileViewerSelecting([target.url])
        } else {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target.url.path(percentEncoded: false))
        }
    }
}
