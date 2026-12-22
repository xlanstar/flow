import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules page's Community Modules (docs/architecture/modules.md#community-modules): each module listed, by name,
/// with a button to install it unless that version is installed. The page loads the list.
struct CommunityModulesSection: View {
    let install: ModuleInstallModel
    /// `modules.list`, for what is installed.
    let modules: [PlayerModule]

    var body: some View {
        Section {
            switch install.catalog {
            case nil:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Loading Community Modules", bundle: #bundle))
                    .frame(maxWidth: .infinity)
            case .failure(let error)?:
                LabeledContent {
                    Button {
                        Task { await install.loadCatalog() }
                    } label: {
                        Text("Try Again", bundle: #bundle)
                    }
                } label: {
                    Text("Can’t Load Community Modules", bundle: #bundle)
                    Text(error.message)
                }
            case .success([])?:
                Text("No modules are listed yet.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            case .success(let listed)?:
                ForEach(listed, content: row)
            }
        } header: {
            Text("Community Modules", bundle: #bundle)
        } footer: {
            Text("Listed after review, each pinned to one version of its file. They still run with Flow’s permissions.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ module: CatalogModule) -> some View {
        LabeledContent {
            if install.isInstalled(module, in: modules) {
                Text("Installed", bundle: #bundle)
                    .foregroundStyle(.secondary)
            } else {
                // Another version installed: the confirmation tells an update from a downgrade.
                Button {
                    install.prepare(.catalog(module))
                } label: {
                    Text("Install", bundle: #bundle)
                }
                // Names the module: every row has one. Voice Control also takes the visible title.
                .accessibilityLabel(Text("Install \(module.name)", bundle: #bundle))
                .accessibilityInputLabels([Text("Install", bundle: #bundle), Text("Install \(module.name)", bundle: #bundle)])
            }
        } label: {
            Text(verbatim: module.name)
            Text(verbatim: module.summary)
            Text(verbatim: "\(module.version) · \(module.license)")
            Link(ModuleDescription.repository(module.repository), destination: module.repository)
        }
    }
}
