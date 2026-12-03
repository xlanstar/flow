import FlowPlayerAPI
import Foundation
import Testing

struct PlayerErrorTests {
    private static func message(_ code: PlayerError.Code, _ language: String) -> String {
        var message = code.message
        message.locale = Locale(identifier: language)
        return String(localized: message)
    }

    @Test func englishIsTheSource() {
        #expect(Self.message(.cannotOpen, "en") == "The file can’t be opened.")
        #expect(Self.message(.unsupportedFormat, "en_US") == "The file format isn’t supported.")
        #expect(Self.message(.cannotOpen, "zh-Hant-TW") == "無法打開檔案。")
    }

    /// The String Catalog has a Traditional Chinese sentence for every code.
    @Test(arguments: PlayerError.Code.allCases)
    func everyCodeIsTranslated(code: PlayerError.Code) {
        let chinese = Self.message(code, "zh-Hant-TW")
        #expect(chinese != Self.message(code, "en"))
        #expect(chinese.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }

    @Test func detailIsTheFailureReason() {
        #expect(PlayerError(.decodeFailed, detail: "videotoolbox: -12909").failureReason == "videotoolbox: -12909")
        #expect(PlayerError(.decodeFailed).failureReason == nil)
    }
}
