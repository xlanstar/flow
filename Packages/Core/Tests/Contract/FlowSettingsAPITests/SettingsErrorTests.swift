import FlowSettingsAPI
import Foundation
import Testing

struct SettingsErrorTests {
    private static func message(_ error: SettingsError, _ language: String) -> String {
        var message = error.message
        message.locale = Locale(identifier: language)
        return String(localized: message)
    }

    @Test func writeFailedNamesTheFile() {
        let error = SettingsError.writeFailed(file: "input.conf", detail: "disk full")
        #expect(Self.message(error, "en") == "input.conf can’t be saved: disk full")
        #expect(Self.message(error, "zh-Hant-TW") == "無法儲存 input.conf：disk full")
    }

    @Test(arguments: [
        SettingsError.notSavable("x"), .invalidValue("x"), .invalidBinding("x"), .fileHasErrors("settings.json"),
        .writeFailed(file: "settings.json", detail: "x"),
    ])
    func everyErrorIsTranslated(error: SettingsError) {
        let chinese = Self.message(error, "zh-Hant-TW")
        #expect(chinese != Self.message(error, "en"))
        #expect(chinese.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }
}
