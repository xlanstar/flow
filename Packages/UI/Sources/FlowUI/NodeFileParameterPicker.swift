import FlowModuleUI
import FlowPlayerAPI
import SwiftUI
import UniformTypeIdentifiers

/// A `.file` parameter: a picker of the files imported for it and, where the module registered an importer, Import…
/// and dropping a file on the row. Only here: MCP, the CLI, and `flow://` name imported files but import none.
struct NodeFileParameterPicker: View {
    @Bindable var editor: FrameNodeEditor
    let index: Int
    let parameter: NodeParameter
    let extensions: [String]
    let importer: NodeFileImporter?
    @State private var isImporting = false

    var body: some View {
        LabeledContent {
            HStack {
                Picker(selection: $editor[string: index, parameter: parameter.name]) {
                    ForEach(editor.options(index, parameter: parameter), id: \.self) { name in
                        if name.isEmpty {
                            Text("None", bundle: #bundle).tag(name)
                        } else {
                            Text(verbatim: name).tag(name)
                        }
                    }
                } label: {
                    Text(parameter.title)
                }
                .labelsHidden()
                if importer != nil {
                    Button(action: showImporter) {
                        Text("Import…", bundle: #bundle)
                    }
                    .accessibilityLabel(Text("Import \(Text(parameter.title))…", bundle: #bundle))
                }
            }
        } label: {
            Text(parameter.title)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: contentTypes, onCompletion: imported)
        .dropDestination(for: URL.self, action: dropped)
    }

    private var contentTypes: [UTType] {
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        return types.isEmpty ? [.item] : types
    }

    private func showImporter() {
        isImporting = true
    }

    private func imported(_ result: Result<URL, any Error>) {
        guard let importer, case .success(let url) = result else { return }
        editor.importFile(url, with: importer, at: index)
    }

    /// The first local file of the parameter's extensions, not a web link, which would be downloaded on the main actor;
    /// none without an importer.
    private func dropped(_ urls: [URL], _: CGPoint) -> Bool {
        let accepted = urls.first { url in
            url.isFileURL && (extensions.isEmpty || extensions.contains { $0.caseInsensitiveCompare(url.pathExtension) == .orderedSame })
        }
        guard let importer, let url = accepted else { return false }
        editor.importFile(url, with: importer, at: index)
        return true
    }
}
