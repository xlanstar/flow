import FlowSettingsAPI
import Foundation
import Testing

struct SettingsIssueTests {
    private static func message(_ issue: SettingsIssue, _ language: String) -> String {
        var message = issue.message
        message.locale = Locale(identifier: language)
        return String(localized: message)
    }

    @Test func syntaxNamesThePosition() {
        let issue = SettingsIssue.syntax(line: 3, column: 5, detail: "expected a value")
        #expect(Self.message(issue, "en") == "settings.json, line 3, column 5: expected a value")
        #expect(Self.message(issue, "zh-Hant-TW") == "settings.json 第 3 行第 5 欄：expected a value")
        #expect(Self.message(.invalidBindings(lines: [2, 7]), "en") == "input.conf: lines that aren’t key bindings: 2, 7")
    }

    @Test(arguments: [
        SettingsIssue.syntax(line: 1, column: 1, detail: "x"), .unreadable(file: "settings.json", detail: "x"),
        .unknownSetting("x"), .notSavable("x"), .invalidValue("x"), .invalidBindings(lines: [1, 3]),
    ])
    func everyIssueIsTranslated(issue: SettingsIssue) {
        let chinese = Self.message(issue, "zh-Hant-TW")
        #expect(chinese != Self.message(issue, "en"))
        #expect(chinese.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }
}
