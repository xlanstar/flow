import FlowPlayerAPI
import FlowSettingsAPI

// `modules.disabled` in settings.json, for the Modules page and the crash alerts (docs/architecture/modules.md#enabling-and-disabling).
extension UserSettings {
    var disabledModules: [String] {
        value(ofSetting: PropertyKey<[String]>.modulesDisabled.name).flatMap([String].init(propertyValue:)) ?? []
    }

    /// `disabledModules` with `id` appended or removed, for writing back; `nil` if it is so already.
    func disabledModules(setting id: String, disabled: Bool) -> [String]? {
        var modules = disabledModules
        guard modules.contains(id) != disabled else { return nil }
        if disabled { modules.append(id) } else { modules.removeAll { $0 == id } }
        return modules
    }
}
