import AppKit
import FlowModuleUI
import SwiftUI
import UniformTypeIdentifiers

/// Under the User Shaders rows: Import… opens shader files, − removes the selected shader once confirmed, Show in
/// Finder opens the module's folder of them.
struct UserShaderListControls: View {
    let editor: UserShaderEditor
    @State private var isImporting = false

    var body: some View {
        HStack {
            Button(action: showImporter) {
                Text("Import…", bundle: #bundle)
            }
            .accessibilityLabel(Text("Import Shaders…", bundle: #bundle))
            // Voice Control also takes the visible title.
            .accessibilityInputLabels([Text("Import…", bundle: #bundle), Text("Import Shaders…", bundle: #bundle)])
            Button(action: editor.removeSelection) {
                Label {
                    Text("Remove Shader", bundle: #bundle)
                } icon: {
                    Image(systemName: "minus")
                }
            }
            .labelStyle(.iconOnly)
            .help(Text("Remove Shader", bundle: #bundle))
            .disabled(editor.selection == nil)
            Spacer()
            if editor.list?.hasDirectory == true {
                Button(action: showInFinder) {
                    Text("Show in Finder", bundle: #bundle)
                }
            }
        }
        .buttonStyle(.borderless)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: contentTypes, allowsMultipleSelection: true, onCompletion: imported)
    }

    private var contentTypes: [UTType] {
        let types = editor.list?.fileExtensions.compactMap { UTType(filenameExtension: $0) } ?? []
        return types.isEmpty ? [.item] : types
    }

    /// Opens the folder, with the selected shader selected if it is imported.
    private func showInFinder() {
        guard let directory = editor.directory() else { return }
        let workspace = NSWorkspace.shared
        if let type = editor.selection, editor.isImported(type) {
            workspace.activateFileViewerSelecting([directory.appending(path: editor.name(of: type))])
        } else {
            workspace.selectFile(nil, inFileViewerRootedAtPath: directory.path(percentEncoded: false))
        }
    }

    private func showImporter() {
        isImporting = true
    }

    private func imported(_ result: Result<[URL], any Error>) {
        guard case .success(let urls) = result else { return }
        editor.importFiles(urls)
    }
}
