import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules page's Community Modules (docs/architecture/modules.md#community-modules): each module listed, by name,
/// with a button to install it, or its version once installed.
struct CommunityModulesSection: View {
    let install: ModuleInstallModel
    /// `modules.list`, for what is installed.
    let modules: [PlayerModule]

    var body: some View {
        Section {
            switch install.catalog {
            case nil, .loading?:
                HStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Loading Community Modules", bundle: #bundle))
                    Spacer()
                }
            case .failed(let error)?:
                LabeledContent {
                    Button(action: install.loadCatalog) {
                        Text("Try Again", bundle: #bundle)
                    }
                } label: {
                    Text("Can’t Load Community Modules", bundle: #bundle)
                    Text(error.message)
                }
            case .loaded(let catalog)?:
                if catalog.isEmpty {
                    Text("No modules are listed yet.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(catalog.sorted(by: Self.byName)) { module in
                        row(module)
                    }
                }
            }
        } header: {
            Text("Community Modules", bundle: #bundle)
        } footer: {
            Text("Listed after review, each pinned to one version of its file. They still run with Flow’s permissions.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
        .task { install.loadCatalog() }
    }

    private func row(_ module: CatalogModule) -> some View {
        LabeledContent {
            if install.installedVersion(of: module, in: modules) == module.version {
                Text("Installed", bundle: #bundle)
                    .foregroundStyle(.secondary)
            } else {
                // Another version installed: the confirmation tells an update from a downgrade.
                Button {
                    install.prepare(module)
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

    private static func byName(_ a: CatalogModule, _ b: CatalogModule) -> Bool {
        switch a.name.localizedStandardCompare(b.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: a.id < b.id
        }
    }
}
