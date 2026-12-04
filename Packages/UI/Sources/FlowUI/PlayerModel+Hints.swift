import FlowPlayerAPI
import Foundation

extension PlayerModel {
    /// Tooltip: `title` and the keys bound to commands that change `property`, from `PlayerAPI.bindings`, e.g.
    /// “Play (Space)”; `title` alone without such a binding.
    func hint(_ title: LocalizedStringResource, changing property: String, locale: Locale = .current) -> String {
        var title = title
        title.locale = locale
        let text = String(localized: title)
        let keys = player.bindings.filter { $0.command.changedProperty == property }.map { $0.key.label(locale: locale) }
        guard !keys.isEmpty else { return text }
        return String(localized: .flowUI("\(text) (\(keys.joined(separator: " ")))", locale: locale))
    }
}
