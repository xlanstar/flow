import FlowPlayerAPI
import SwiftUI

/// A module's switch, writing `modules.disabled`, with why it failed, waits for a restart, or cannot be turned off.
struct ModuleRow: View {
    @Bindable var model: SettingsModel
    let module: PlayerModule

    var body: some View {
        Toggle(isOn: $model[isModuleEnabled: module.id]) {
            Text(verbatim: module.name)
            if let status {
                Text(status)
            }
        }
        .disabled(!model.canToggle(module))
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
