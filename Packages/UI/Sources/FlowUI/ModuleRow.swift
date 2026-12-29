import AppKit
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// A module of the Modules page. Installed: its switch, writing `modules.disabled`, with why it failed, waits for a
/// restart, or cannot be turned off; a third-party module's placement, its update, and a menu to show its data folder or
/// uninstall it. In Community Modules: its summary, and a button to install the version listed unless it is installed.
/// Third-party modules also show their version and repository, or where else they came from.
struct ModuleRow: View {
    @Bindable var model: SettingsModel
    /// `nil` without a `ModuleInstaller`.
    let install: ModuleInstallModel?
    let entry: ModuleListEntry
    @State private var isConfirmingUninstall = false

    var body: some View {
        LabeledContent {
            HStack {
                if let install {
                    installButton(install)
                }
                if let module = entry.module {
                    if let install, module.version != nil {
                        actions(install, module)
                    }
                    Toggle(isOn: $model[isModuleEnabled: module.id]) {
                        Text(verbatim: module.name)
                    }
                    .labelsHidden()
                    .disabled(!model.canToggle(module))
                }
            }
        } label: {
            Text(verbatim: entry.name)
            if let version = entry.version {
                origin(version)
            }
            if let summary = entry.listed?.summary {
                Text(verbatim: summary)
            }
            if let module = entry.module {
                if let placement = module.placement.flatMap({ ModuleDescription.placement($0, name: model.moduleName) }) {
                    Text(placement)
                }
                if let status = status(module) {
                    Text(status)
                }
            }
        }
    }

    @ViewBuilder
    private func origin(_ version: String) -> some View {
        if let repository = entry.repository {
            HStack(spacing: 6) {
                Text(verbatim: version)
                RepositoryLink(url: repository)
            }
            // A link does not take the size of the texts below the title.
            .font(.subheadline)
        } else {
            Text(verbatim: [version, entry.module?.source.map(ModuleDescription.source)].compactMap(\.self).joined(separator: " · "))
        }
    }

    /// The update found, else the version listed unless it is installed.
    @ViewBuilder
    private func installButton(_ install: ModuleInstallModel) -> some View {
        // Labels name the module: every row can have a button. Voice Control also takes the visible title.
        if let update = install.update(for: entry.id) {
            Button {
                install.prepare(update.source)
            } label: {
                Text("Update to \(update.newVersion)", bundle: #bundle)
            }
            .accessibilityLabel(Text("Update \(entry.name) to \(update.newVersion)", bundle: #bundle))
            .accessibilityInputLabels([
                Text("Update to \(update.newVersion)", bundle: #bundle),
                Text("Update \(entry.name) to \(update.newVersion)", bundle: #bundle),
            ])
        } else if let listed = entry.installable {
            // Another version installed: the confirmation tells an update from a downgrade.
            let title = entry.version == listed.version ? Text("Install", bundle: #bundle) : Text("Install \(listed.version)", bundle: #bundle)
            let release = "\(entry.name) \(listed.version)"
            Button {
                install.prepare(.catalog(listed))
            } label: {
                title
            }
            .accessibilityLabel(Text("Install \(release)", bundle: #bundle))
            .accessibilityInputLabels([title, Text("Install \(entry.name)", bundle: #bundle)])
        }
    }

    private func actions(_ install: ModuleInstallModel, _ module: PlayerModule) -> some View {
        let folder = install.dataFolder(of: module.id)
        return Menu {
            Button {
                if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } label: {
                Text("Show Data in Finder", bundle: #bundle)
            }
            .disabled(folder == nil)
            Divider()
            Button(role: .destructive) {
                isConfirmingUninstall = true
            } label: {
                Text("Uninstall…", bundle: #bundle)
            }
            .disabled(!install.canUninstall(module))
        } label: {
            Label {
                Text("More for \(module.name)", bundle: #bundle)
            } icon: {
                Image(systemName: "ellipsis.circle")
            }
            .labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("More for \(module.name)", bundle: #bundle))
        .confirmationDialog(Text("Uninstall “\(module.name)”?", bundle: #bundle), isPresented: $isConfirmingUninstall) {
            Button(role: .destructive) {
                install.uninstall(module.id)
            } label: {
                Text("Uninstall", bundle: #bundle)
            }
        } message: {
            Text("It stops now and is removed when Flow restarts. Its data stays.", bundle: #bundle)
        }
    }

    /// Kinds and failures are not translated, as component ids (docs/architecture/player-api.md#localization).
    private func status(_ module: PlayerModule) -> LocalizedStringResource? {
        if let failure = module.failure {
            return .flowUI("Couldn’t start: \(failure)")
        }
        if module.needsRestart {
            return .flowUI("Removed or updated; restart Flow to finish.")
        }
        if !module.onlyProviderOf.isEmpty {
            let kinds = module.onlyProviderOf.joined(separator: ", ")
            return model[isModuleEnabled: module.id]
                ? .flowUI("Can’t be turned off: no other module provides \(kinds).")
                : .flowUI("Stays on: no other module provides \(kinds).")
        }
        return nil
    }
}
