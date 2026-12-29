import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os

/// The files behind the types of a node list, e.g. user shaders (docs/settings.md#settings-window): imported and deleted only
/// through the module's `ModuleFileList`, with their entries in the list.
@MainActor
@Observable
final class NodeFileLibrary {
    /// The list the files' types go in.
    @ObservationIgnored let editor: NodeListEditor
    @ObservationIgnored private let fileList: @MainActor () -> ModuleFileList?
    /// What the module imported, read again after an import or a removal.
    private(set) var files: [ModuleFileList.File] = []
    /// The file waiting for the user to confirm its removal.
    var pendingRemoval: ModuleFileList.File?

    /// - Parameter list: The module's, looked up on each use: `nil` while no module offers it, e.g. one turned off.
    init(editor: NodeListEditor, list: @escaping @MainActor () -> ModuleFileList?) {
        self.editor = editor
        fileList = list
    }

    var list: ModuleFileList? {
        fileList()
    }

    /// Reads the imported files again; none while no module offers them.
    func reload() {
        do {
            files = try list?.files() ?? []
        } catch {
            fail("listing node files", error)
        }
    }

    /// The imported file whose type is `type`.
    func file(ofType type: String) -> ModuleFileList.File? {
        files.first { $0.nodeType == type }
    }

    /// Another entry of the file's type.
    func add(_ file: ModuleFileList.File) {
        editor.append([NodeListEditor.entry(file.nodeType, parameters: file.parameters)])
    }

    /// The files of `urls` the list takes, imported in order, each added to the node list unless an entry has its type; a
    /// failure stops there and says why. The last one imported is selected.
    func importFiles(_ urls: [URL]) {
        guard editor.canEdit, let list else { return }
        var imported: [String] = []
        for url in urls where accepts(url) {
            do {
                try imported.append(list.importFile(url))
            } catch {
                fail("import \(url.lastPathComponent)", error)
                break
            }
        }
        reload()
        let files = imported.compactMap { name in files.first { $0.name == name } }
        var entries = editor.nodes
        let count = entries.count
        for file in files where !entries.contains(where: { $0["type"] == .string(file.nodeType) }) {
            entries.append(NodeListEditor.entry(file.nodeType, parameters: file.parameters))
        }
        editor.append(Array(entries[count...]))
        if let last = files.last { editor.selection = entries.firstIndex { $0["type"] == .string(last.nodeType) } }
    }

    /// A local file of the list's extensions: a dropped web link would be downloaded on the main actor.
    func accepts(_ url: URL) -> Bool {
        url.isFileURL && list?.fileExtensions.contains { $0.caseInsensitiveCompare(url.pathExtension) == .orderedSame } == true
    }

    /// Deletes the imported file, and every entry of its type.
    func remove(_ file: ModuleFileList.File) {
        guard editor.canEdit, let list else { return }
        do {
            try list.remove(file.name)
        } catch {
            return fail("remove \(file.name)", error)
        }
        editor.removeEntries(ofType: file.nodeType)
        reload()
    }

    /// What Show in Finder selects: the selected entry's file, else the folder, made if missing; says why if it cannot.
    func finderTarget() -> (url: URL, isFile: Bool)? {
        do {
            guard let directory = try list?.directory() else { return nil }
            guard let index = editor.selection, let file = file(ofType: editor.typeID(at: index)) else { return (directory, false) }
            return (directory.appending(path: file.name), true)
        } catch {
            fail("node file folder", error)
            return nil
        }
    }

    /// The confirmation shows; set to `false` to dismiss it.
    var isConfirmingRemoval: Bool {
        get { pendingRemoval != nil }
        set { if !newValue { pendingRemoval = nil } }
    }

    private func fail(_ action: String, _ error: any Error) {
        SettingsModel.log.failure(.error, "\(action) failed", error)
        editor.model.errorMessage = error.localizedDescription
    }
}
