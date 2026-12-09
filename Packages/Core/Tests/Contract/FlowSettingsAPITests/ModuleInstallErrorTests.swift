import FlowSettingsAPI
import Foundation
import Testing

struct ModuleInstallErrorTests {
    private static func message(_ error: ModuleInstallError, _ language: String) -> String {
        var message = error.message
        message.locale = Locale(identifier: language)
        return String(localized: message)
    }

    @Test func detailsStayInEnglish() {
        let error = ModuleInstallError.multipleModuleAssets(["a.flowmodule", "b.flowmodule"])
        #expect(Self.message(error, "en") == "The GitHub release has more than one .flowmodule file: a.flowmodule, b.flowmodule")
        #expect(Self.message(.httpStatus(404), "zh-Hant-TW") == "GitHub 傳回 HTTP 404。")
    }

    @Test(arguments: [
        ModuleInstallError.invalidModule("x"), .notPrepared, .notInstalled("x"), .failed("x"), .unsupportedURL, .noModuleAsset,
        .multipleModuleAssets(["x"]), .httpStatus(403), .network("x"), .cancelled,
    ])
    func everyErrorIsTranslated(error: ModuleInstallError) {
        let chinese = Self.message(error, "zh-Hant-TW")
        #expect(chinese != Self.message(error, "en"))
        #expect(chinese.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }
}
