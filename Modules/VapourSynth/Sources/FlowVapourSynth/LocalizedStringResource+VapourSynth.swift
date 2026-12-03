import Foundation

extension LocalizedStringResource {
    /// A string from FlowVapourSynth's String Catalog.
    ///
    /// - Parameter locale: `.current` follows the app's language; others pick that language, for tests.
    static func vapourSynth(_ key: String.LocalizationValue, locale: Locale = .current) -> Self {
        LocalizedStringResource(key, locale: locale, bundle: #bundle)
    }
}
