import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Modules page's list: the modules of `modules.list` and Community Modules `filter` includes
/// (docs/architecture/modules.md#community-modules). The page loads Community Modules.
struct ModuleListSection: View {
    let model: SettingsModel
    /// `nil` without a `ModuleInstaller`: no Community Modules.
    let install: ModuleInstallModel?
    @Binding var filter: ModuleFilter

    var body: some View {
        let all = entries
        let shown = all.filter(filter.includes)
        Section {
            ForEach(shown) { entry in
                ModuleRow(model: model, install: install, entry: entry)
            }
            if let install, filter.installation != .installed, !isCatalogLoaded {
                catalogStatus(install)
            } else if shown.isEmpty {
                empty(all)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("A module turned off stops at once; the video playing switches to other modules right away.", bundle: #bundle)
                if install != nil {
                    Text("Modules run inside Flow with its permissions. Install only modules you trust.", bundle: #bundle)
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    private var entries: [ModuleListEntry] {
        ModuleListEntry.entries(
            modules: model.player.value(of: .modulesList),
            listed: (try? install?.catalog?.get()) ?? [],
            uninstalled: install?.uninstalled ?? []
        )
    }

    private var isCatalogLoaded: Bool {
        if case .success? = install?.catalog { true } else { false }
    }

    /// Loading, or why it failed.
    @ViewBuilder
    private func catalogStatus(_ install: ModuleInstallModel) -> some View {
        if case .failure(let error)? = install.catalog {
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
        } else {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text("Loading Community Modules", bundle: #bundle))
                .frame(maxWidth: .infinity)
        }
    }

    /// Offers the modules built in where only hiding them empties the list: the sidebar's search finds them too.
    private func empty(_ entries: [ModuleListEntry]) -> some View {
        var withBuiltIn = filter
        withBuiltIn.hidesBuiltIn = false
        return LabeledContent {
            if entries.contains(where: withBuiltIn.includes) {
                Button {
                    filter.hidesBuiltIn = false
                } label: {
                    Text("Show Built-in Modules", bundle: #bundle)
                }
            }
        } label: {
            Text("No matching modules", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }
}
