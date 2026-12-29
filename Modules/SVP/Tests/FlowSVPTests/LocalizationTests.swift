@testable import FlowSVP
import Foundation
import Testing

struct LocalizationTests {
    /// The languages besides English (docs/architecture/player-api.md#localization).
    static let languages = ["de", "es", "fr", "ja", "ko", "zh-Hans", "zh-Hant"]

    /// Every string in FlowSVP's catalog is translated into every language.
    @Test(arguments: languages) func catalogIsTranslated(language: String) throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/FlowSVP/Localizable.xcstrings").standardized
        let catalog = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        #expect(!strings.isEmpty)
        for (key, entry) in strings {
            let unit = (entry["localizations"] as? [String: Any])?[language] as? [String: Any]
            let state = (unit?["stringUnit"] as? [String: Any])?["state"] as? String
            #expect(state == "translated", "\(key)")
        }
    }

    /// The built bundle holds every language, not only the catalog.
    @Test(arguments: languages) func bundleResolves(language: String) {
        let english = "Needs VapourSynth, with its module turned on."
        #expect(String(localized: .svp("Needs VapourSynth, with its module turned on.", locale: Locale(identifier: language))) != english)
    }
}
