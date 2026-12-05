import FlowModuleUI
import FlowPlayerAPI
import SwiftUI
import UniformTypeIdentifiers

/// The module's settings page: whether VapourSynth was found, where to look, the imported scripts, and the plugins.
struct VapourSynthSettingsView: View {
    @Bindable var model: VapourSynthModel
    @Environment(\.saveSetting) private var saveSetting
    @Environment(\.nodeFilesChanged) private var nodeFilesChanged
    @State private var pathDraft = ""
    @State private var isImporting = false
    @FocusState private var isEditingPath: Bool

    var body: some View {
        Form {
            Section {
                VapourSynthStatusView(availability: model.availability)
                TextField(text: $pathDraft, prompt: Text("Search Homebrew", bundle: #bundle)) {
                    Text("Library Path", bundle: #bundle)
                }
                .disabled(saveSetting == nil)
                .focused($isEditingPath)
                .onSubmit(savePath)
                // Leaving the field keeps the edit too, as other settings apply without Return.
                .onChange(of: isEditingPath) { if !isEditingPath { savePath() } }
            } footer: {
                VStack(alignment: .leading) {
                    Text("The path to libvsscript.dylib; leave it empty to find the Homebrew install.", bundle: #bundle)
                    Text("VapourSynth runs with the Python whose site-packages holds the library.", bundle: #bundle)
                    if saveSetting == nil {
                        Text("Set “vapoursynth.path” in settings.json.", bundle: #bundle)
                    }
                }
                .foregroundStyle(.secondary)
            }
            if let socket = model.svpSocket {
                SVPStatusView(socket: socket)
            }
            Section {
                ForEach(model.scriptNames, id: \.self) { name in
                    VapourSynthScriptRow(name: name) {
                        model.editScript(name)
                    } remove: {
                        model.removeScript(name, nodeFilesChanged: nodeFilesChanged)
                    }
                }
                if model.scriptNames.isEmpty {
                    Text("No scripts imported.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
                Button {
                    isImporting = true
                } label: {
                    Text("Import…", bundle: #bundle)
                }
            } header: {
                Text("Scripts", bundle: #bundle)
            } footer: {
                Text("A script reads the clip video_in and calls set_output(). Importing a script of the same name replaces it.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
            if case .found(let installation) = model.availability {
                VapourSynthPluginsView(plugins: model.plugins, installation: installation, list: model.listInstalledPlugins)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.vapourSynthScript], allowsMultipleSelection: true) { result in
            if case .success(let files) = result { model.importScripts(files, nodeFilesChanged: nodeFilesChanged) }
        }
        .sheet(item: $model.editedScript) { draft in
            VapourSynthScriptEditor(draft: draft, model: model)
        }
        .alert(Text("Can’t Change the Scripts", bundle: #bundle), isPresented: $model.isShowingScriptError, presenting: model.scriptError) { _ in
        } message: { message in
            Text(message)
        }
        .onChange(of: model.path, initial: true) { pathDraft = model.path }
        .onDisappear(perform: savePath)
        .task { model.reloadScripts(nodeFilesChanged: nodeFilesChanged) }
    }

    private func savePath() {
        let path = pathDraft.trimmingCharacters(in: .whitespaces)
        guard path != model.path else { return }
        saveSetting?(.vapourSynthPath, to: path)
    }
}

extension UTType {
    /// `.vpy`, Python source.
    static let vapourSynthScript = UTType(filenameExtension: VapourSynthScripts.fileExtension, conformingTo: .pythonScript) ?? .pythonScript
}
