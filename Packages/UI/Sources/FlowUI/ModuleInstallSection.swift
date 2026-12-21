import SwiftUI
import UniformTypeIdentifiers

/// The Modules page's install controls: a `.flowmodule` file, also dropped on the page, or a GitHub URL; and the check
/// for newer releases of the modules installed from GitHub or Community Modules.
struct ModuleInstallSection: View {
    let install: ModuleInstallModel
    @State private var isImporting = false
    @State private var gitHubURL = ""

    var body: some View {
        Section {
            LabeledContent {
                Button(action: showImporter) {
                    Text("Choose File…", bundle: #bundle)
                }
                .accessibilityLabel(Text("Choose Module File…", bundle: #bundle))
                // Voice Control also takes the visible title.
                .accessibilityInputLabels([Text("Choose File…", bundle: #bundle), Text("Choose Module File…", bundle: #bundle)])
            } label: {
                Text("Install from File", bundle: #bundle)
                Text("A .flowmodule file; you can also drop one on this page.", bundle: #bundle)
            }
            LabeledContent {
                HStack {
                    TextField(text: $gitHubURL, prompt: Text(verbatim: "https://github.com/owner/repo")) {
                        Text("GitHub URL", bundle: #bundle)
                    }
                    .labelsHidden()
                    .onSubmit(installFromGitHub)
                    Button(action: installFromGitHub) {
                        Text("Install", bundle: #bundle)
                    }
                    .accessibilityLabel(Text("Install from GitHub", bundle: #bundle))
                    .accessibilityInputLabels([Text("Install", bundle: #bundle), Text("Install from GitHub", bundle: #bundle)])
                    .disabled(gitHubRelease == nil)
                }
            } label: {
                Text("Install from GitHub", bundle: #bundle)
                Text("A repository, a release, a module’s folder, or a .flowmodule download.", bundle: #bundle)
            }
            LabeledContent {
                if install.isCheckingForUpdates {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: install.checkForUpdates) {
                        Text("Check for Updates", bundle: #bundle)
                    }
                }
            } label: {
                Text("Updates", bundle: #bundle)
                updateStatus
            }
        } header: {
            Text("Install Modules", bundle: #bundle)
        } footer: {
            Text("Modules run inside Flow with its permissions. Install only modules you trust.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.flowModule], onCompletion: imported)
    }

    private var updateStatus: Text {
        switch install.updates?.count {
        case nil: Text("Of the modules installed from GitHub or Community Modules.", bundle: #bundle)
        case 0: Text("All modules are up to date.", bundle: #bundle)
        case let count?: Text("Updates available: \(count)", bundle: #bundle)
        }
    }

    /// Any https URL: the installer tells what it takes.
    private var gitHubRelease: URL? {
        URL(string: gitHubURL.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    private func installFromGitHub() {
        guard let url = gitHubRelease else { return }
        install.prepare(url)
    }

    private func showImporter() {
        isImporting = true
    }

    private func imported(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else { return }
        install.prepare(url)
    }
}

extension UTType {
    /// `.flowmodule`, which the app declares.
    static let flowModule = UTType(exportedAs: "dev.lanstar.flow.module", conformingTo: .archive)
}
