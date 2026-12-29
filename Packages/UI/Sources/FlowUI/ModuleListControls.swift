import SwiftUI
import UniformTypeIdentifiers

/// Atop the Modules page: its search, the Filter menu, and the Add menu, which installs a `.flowmodule` file or from a
/// GitHub URL.
struct ModuleListControls: View {
    @Binding var filter: ModuleFilter
    /// `nil` without a `ModuleInstaller`: no Add menu.
    let install: ModuleInstallModel?
    @State private var isImporting = false
    @State private var isEnteringURL = false
    @State private var enteredURL: URL?

    var body: some View {
        HStack {
            ModuleSearchField(text: $filter.query)
            filterMenu
            if install != nil {
                addMenu
            }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.flowModule], onCompletion: imported)
        // Prepares once dismissed: the confirmation is a sheet too.
        .sheet(isPresented: $isEnteringURL, onDismiss: installEnteredURL) {
            ModuleGitHubSheet { enteredURL = $0 }
        }
    }

    private var filterMenu: some View {
        Menu {
            Toggle(isOn: $filter[isShowingOnly: .installed]) {
                Text("Installed", bundle: #bundle)
            }
            Toggle(isOn: $filter[isShowingOnly: .notInstalled]) {
                Text("Not Installed", bundle: #bundle)
            }
            Divider()
            Toggle(isOn: $filter.hidesBuiltIn) {
                Text("Hide Built-in Modules", bundle: #bundle)
            }
        } label: {
            Label {
                Text("Filter", bundle: #bundle)
            } icon: {
                Image(systemName: "line.3.horizontal.decrease")
            }
            .labelStyle(.iconOnly)
        }
        .fixedSize()
        .help(Text("Filter", bundle: #bundle))
    }

    private var addMenu: some View {
        Menu {
            Button {
                isImporting = true
            } label: {
                Text("Choose File…", bundle: #bundle)
            }
            Button {
                isEnteringURL = true
            } label: {
                Text("Install from GitHub…", bundle: #bundle)
            }
        } label: {
            Text("Add", bundle: #bundle)
        }
        .fixedSize()
    }

    private func imported(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else { return }
        install?.prepare(url)
    }

    private func installEnteredURL() {
        guard let url = enteredURL else { return }
        enteredURL = nil
        install?.prepare(url)
    }
}

extension UTType {
    /// `.flowmodule`, which the app declares.
    static let flowModule = UTType(exportedAs: "dev.lanstar.flow.module", conformingTo: .archive)
}
