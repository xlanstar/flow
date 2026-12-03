@testable import FlowSettings
import FlowPlayerAPI
import Testing

struct JSONCTests {
    @Test func readsCommentsAndTrailingCommas() throws {
        let document = try JSONCDocument(parsing: """
        // Flow
        {
            /* volume */ "audio.volume": 80, // percent
            "playback.rate": 1.5,
            "mcp.enabled": true,
            "name": "a\\"b\\u00e9\\ud83c\\udfac",
            "list": [1, [2], {"x": null},],
            "none": null,
        }
        """)
        #expect(document.values.mapValues(PropertyValue.init) == [
            "audio.volume": .int(80),
            "playback.rate": .double(1.5),
            "mcp.enabled": .bool(true),
            "name": .string("a\"bé🎬"),
            "list": .array([.int(1), .array([.int(2)]), .object(["x": .null])]),
            "none": .null,
        ])
        #expect(document.members.map(\.key) == ["audio.volume", "playback.rate", "mcp.enabled", "name", "list", "none"])
    }

    @Test func rangesCoverKeysAndValues() throws {
        let text = #"{ "a": 1, "b" : "x" }"#
        let document = try JSONCDocument(parsing: text)
        let bytes = Array(text.utf8)
        #expect(document.members.map { String(decoding: bytes[$0.valueRange], as: UTF8.self) } == ["1", #""x""#])
        #expect(document.members.map(\.keyStart) == [2, 10])
        #expect(document.braces?.open == 0)
        #expect(document.braces?.close == bytes.count - 1)
    }

    @Test func objectsKeepMemberOrder() throws {
        let document = try JSONCDocument(parsing: #"{"nodes": [{"type": "a", "bypass": true, "type": "b"}]}"#)
        #expect(document.values.mapValues(PropertyValue.init) == [
            "nodes": .array([.object(["type": .string("b"), "bypass": .bool(true)])]),
        ])
    }

    @Test func lastRepeatedKeyCounts() throws {
        #expect(try JSONCDocument(parsing: #"{"a": 1, "a": 2}"#).values == ["a": .int(2)])
    }

    @Test(arguments: ["", "  \n// nothing\n", "/* a */", "\u{FEFF}"])
    func emptyTextIsEmpty(text: String) throws {
        let document = try JSONCDocument(parsing: text)
        #expect(document.members.isEmpty)
        #expect(document.braces == nil)
    }

    @Test func numbersKeepTheirKind() throws {
        let values = try JSONCDocument(parsing: #"{"a": -0, "b": 1e2, "c": 99999999999999999999, "d": -2.5E-1}"#).values
        #expect(values == ["a": .int(0), "b": .double(100), "c": .double(1e20), "d": .double(-0.25)])
    }

    @Test(arguments: [
        (#"{"a": 1 "b": 2}"#, 1, 9, "expected “,” or “}”"),
        ("{\n  \"a\": ,\n}", 2, 8, "expected a value"),
        (#"{"a": 01}"#, 1, 8, "expected “,” or “}”"),
        (#"{"a": tru}"#, 1, 7, "expected a value"),
        (#"{"a" 1}"#, 1, 6, "expected “:” after the key"),
        (#"{a: 1}"#, 1, 2, "expected a key or “}”"),
        (#"{"a": 1,, }"#, 1, 9, "expected a key"),
        (#"{"é": "x}"#, 1, 7, "unterminated string"),
        ("{} x", 1, 4, "unexpected text after the closing “}”"),
        ("[1]", 1, 1, "expected “{”"),
        ("{ /* open", 1, 3, "unterminated comment"),
        (#"{"a": "\q"}"#, 1, 8, "invalid escape"),
        (#"{"a": 1."#, 1, 9, "invalid number"),
        ("{\"a\": 1", 1, 8, "expected “,” or “}”"),
    ])
    func syntaxErrorsHavePositions(text: String, line: Int, column: Int, detail: String) {
        #expect(throws: JSONCDocument.SyntaxError(line: line, column: column, detail: detail)) {
            try JSONCDocument(parsing: text)
        }
    }
}
