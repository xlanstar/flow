import Foundation

extension LocalizedStringResource {
    /// A string from FlowSVP's String Catalog.
    ///
    /// - Parameter locale: `.current` follows the app's language; others pick that language, for tests.
    static func svp(_ key: String.LocalizationValue, locale: Locale = .current) -> Self {
        LocalizedStringResource(key, locale: locale, bundle: #bundle)
    }
}
