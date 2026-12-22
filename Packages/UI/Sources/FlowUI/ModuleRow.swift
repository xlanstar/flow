import AppKit
import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// A module's switch, writing `modules.disabled`, with why it failed, waits for a restart, or cannot be turned off; a
/// third-party module's version, source, and placement, its update, and a menu to show its data folder or uninstall it.
struct ModuleRow: View {
    @Bindable var model: SettingsModel
    /// `nil` without a `ModuleInstaller`.
    let install: ModuleInstallModel?
    let module: PlayerModule
    @State private var isConfirmingUninstall = false

    var body: some View {
        LabeledContent {
            HStack {
                if let update = install?.update(for: module.id) {
                    Button {
                        install?.prepare(update.source)
                    } label: {
                        Text("Update to \(update.newVersion)", bundle: #bundle)
                    }
                    // Names the module: several rows can offer an update. Voice Control also takes the visible title.
                    .accessibilityLabel(Text("Update \(module.name) to \(update.newVersion)", bundle: #bundle))
                    .accessibilityInputLabels([
                        Text("Update to \(update.newVersion)", bundle: #bundle),
                        Text("Update \(module.name) to \(update.newVersion)", bundle: #bundle),
                    ])
                }
                if let install, module.version != nil {
                    actions(install)
                }
                Toggle(isOn: $model[isModuleEnabled: module.id]) {
                    Text(verbatim: module.name)
                }
                .labelsHidden()
                .disabled(!model.canToggle(module))
            }
        } label: {
            Text(verbatim: module.name)
            if let version = module.version {
                Text(verbatim: [version, module.source.map(ModuleDescription.source)].compactMap(\.self).joined(separator: " · "))
            }
            if let placement = module.placement.flatMap({ ModuleDescription.placement($0, name: model.moduleName) }) {
                Text(placement)
            }
            if let status {
                Text(status)
            }
        }
    }

    private func actions(_ install: ModuleInstallModel) -> some View {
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

    /// Kinds and failures are not translated, as component ids (docs/architecture/player-api.md#本地化).
    private var status: LocalizedStringResource? {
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
