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
        let error = ModuleInstallError.multipleModules(["com.example.a", "com.example.b"])
        #expect(Self.message(error, "en") == """
        This repository or release has more than one module: com.example.a, com.example.b. \
        Use the URL of a module’s folder or .flowmodule file.
        """)
        #expect(Self.message(.httpStatus(404), "zh-Hant-TW") == "伺服器傳回 HTTP 404。")
    }

    @Test(arguments: [
        ModuleInstallError.invalidModule("x"), .notPrepared, .notInstalled("x"), .failed("x"), .unsupportedURL, .noModuleAsset,
        .multipleModules(["x"]), .httpStatus(403), .network("x"), .checksumMismatch, .notListed("x"), .cancelled,
    ])
    func everyErrorIsTranslated(error: ModuleInstallError) {
        let chinese = Self.message(error, "zh-Hant-TW")
        #expect(chinese != Self.message(error, "en"))
        #expect(chinese.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }
}
