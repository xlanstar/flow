import Foundation
import Testing

enum Localization {
    /// `resource` in `language`, whatever the test process's language.
    static func resolve(_ resource: LocalizedStringResource, _ language: String) -> String {
        var resource = resource
        resource.locale = Locale(identifier: language)
        return String(localized: resource)
    }
}

struct LocalizationTests {
    /// Every string in FlowUI's catalog has a Traditional Chinese translation (docs/architecture/player-api.md#本地化).
    @Test func catalogIsTranslated() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/FlowUI/Localizable.xcstrings").standardized
        let catalog = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: [String: Any]])
        #expect(!strings.isEmpty)
        for (key, entry) in strings {
            let unit = (entry["localizations"] as? [String: Any])?["zh-Hant"] as? [String: Any]
            let state = (unit?["stringUnit"] as? [String: Any])?["state"] as? String
            #expect(state == "translated", "\(key)")
        }
    }
}
