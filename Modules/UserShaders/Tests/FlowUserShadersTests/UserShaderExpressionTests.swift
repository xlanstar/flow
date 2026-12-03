import FlowUserShaders
import Testing

/// `UserShaderExpression`: mpv's RPN for `//!WIDTH`, `//!HEIGHT`, and `//!WHEN`.
@Suite("User shader expressions")
struct UserShaderExpressionTests {
    static func evaluate(_ text: String) throws -> Double {
        try UserShaderExpression(parsing: text).evaluate { reference in
            switch reference {
            case .width("HOOKED"): 1920
            case .height("HOOKED"): 1080
            case .width("OUTPUT"): 3840
            case .variable("strength"): 0.5
            default: nil
            }
        }
    }

    @Test(
        "Values",
        arguments: [
            ("2", 2.0),
            ("HOOKED.w 2 *", 3840),
            ("HOOKED.width", 1920),
            ("HOOKED.height 3 /", 360),
            ("HOOKED.w HOOKED.h -", 840),
            ("1 2 + 4 *", 12),
            ("7.5 2 %", 1.5),
            ("-7 2 %", -1),
            ("OUTPUT.w HOOKED.w >", 1),
            ("OUTPUT.w HOOKED.w <", 0),
            ("OUTPUT.w HOOKED.w 2 * =", 1),
            ("0.3 0.1 0.2 + =", 1),
            ("1 2 =", 0),
            ("0 0 =", 1),
            ("-2 -2 =", 1),
            ("0 !", 1),
            ("3 !", 0),
            ("strength 2 *", 1),
            (".5 1e1 *", 5),
            ("  HOOKED.w\t2  /  ", 960),
        ]
    )
    func values(text: String, value: Double) throws {
        #expect(try Self.evaluate(text) == value)
    }

    @Test(
        "Parse errors",
        arguments: [
            ("", UserShaderExpressionError.empty),
            ("   ", .empty),
            ("+", .stackUnderflow),
            ("1 +", .stackUnderflow),
            ("!", .stackUnderflow),
            ("1 2", .unusedOperands(1)),
            ("1 2 3 +", .unusedOperands(1)),
            ("2x", .invalidNumber("2x")),
            ("1.2.3", .invalidNumber("1.2.3")),
            (".5.", .invalidNumber(".5.")),
        ]
    )
    func parseErrors(text: String, error: UserShaderExpressionError) {
        #expect(throws: error) { try UserShaderExpression(parsing: text) }
    }

    @Test(
        "Evaluation errors",
        arguments: [
            ("LUMA.w", UserShaderExpressionError.unresolved(.width("LUMA"))),
            ("HOOKED.w missing *", .unresolved(.variable("missing"))),
            ("1 0 /", .notFinite),
            ("1 0 %", .notFinite),
        ]
    )
    func evaluationErrors(text: String, error: UserShaderExpressionError) {
        #expect(throws: error) { try Self.evaluate(text) }
    }

    @Test("References are what the expression reads")
    func references() throws {
        let expression = try UserShaderExpression(parsing: "OUTPUT.w HOOKED.w / 1.3 > OUTPUT.h HOOKED.h / 1.3 > * mode quality = *")
        #expect(expression.references == [
            .width("OUTPUT"), .height("OUTPUT"), .width("HOOKED"), .height("HOOKED"), .variable("mode"), .variable("quality"),
        ])
        #expect(try UserShaderExpression(parsing: "2 3 *").references.isEmpty)
    }

    @Test("Hand-built terms are checked when evaluated")
    func unchecked() {
        #expect(throws: UserShaderExpressionError.stackUnderflow) { try UserShaderExpression(terms: [.binary(.add)]).evaluate { _ in nil } }
        #expect(throws: UserShaderExpressionError.unusedOperands(1)) {
            try UserShaderExpression(terms: [.constant(1), .constant(2)]).evaluate { _ in nil }
        }
        #expect(throws: UserShaderExpressionError.empty) { try UserShaderExpression(terms: []).evaluate { _ in nil } }
    }

    @Test("Output sizes below one pixel are rejected", arguments: [0.4, -2, 0])
    func invalidSize(width: Double) {
        var pass = UserShaderPass()
        pass.width = UserShaderExpression(terms: [.constant(width)])
        #expect(throws: UserShaderExpressionError.invalidSize(width.rounded())) {
            try pass.outputSize { _ in 100 }
        }
    }
}
