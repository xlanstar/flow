import FlowPlayerAPI

// The Modules page: `modules.disabled` in settings.json (docs/architecture/modules.md#enabling-and-disabling).
extension SettingsModel {
    /// Not in settings.json's `modules.disabled`; setting it writes the list, appending or removing only `id`.
    subscript(isModuleEnabled id: String) -> Bool {
        get { !settings.disabledModules.contains(id) }
        set {
            guard let disabled = settings.disabledModules(setting: id, disabled: !newValue) else { return }
            set(PropertyKey<[String]>.modulesDisabled.name, to: disabled.propertyValue)
        }
    }

    /// A module was removed or updated while Flow runs; that takes a restart (docs/architecture/modules.md#external-modules).
    var needsRestart: Bool {
        player.value(of: .modulesList).contains(where: \.needsRestart)
    }

    /// Its switch works: settings.json can be edited, it is not retired, and turning it off leaves every required kind
    /// provided. One kept on that settings.json turns off can still be turned on.
    func canToggle(_ module: PlayerModule) -> Bool {
        guard canEdit, !module.needsRestart else { return false }
        return module.onlyProviderOf.isEmpty || !self[isModuleEnabled: module.id]
    }

    /// The name `modules.list` gives the module `id`, else the id.
    func moduleName(_ id: String) -> String {
        player.value(of: .modulesList).first { $0.id == id }?.name ?? id
    }
}
