import Foundation

extension LocalizedStringResource {
    /// A string from FlowUI's String Catalog (docs/architecture/player-api.md#localization).
    ///
    /// - Parameter locale: `.current` follows the app's language; others pick that language, for tests.
    static func flowUI(_ key: String.LocalizationValue, locale: Locale = .current) -> Self {
        LocalizedStringResource(key, locale: locale, bundle: #bundle)
    }
}
