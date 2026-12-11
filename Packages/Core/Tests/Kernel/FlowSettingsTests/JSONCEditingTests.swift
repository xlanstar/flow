@testable import FlowSettings
import FlowPlayerAPI
import Testing

/// Editing keeps the rest of the text: what the settings window writes must not lose hand-written comments or order.
struct JSONCEditingTests {
    @Test(arguments: [
        // Replaces the value in place.
        ("{\n  // loud\n  \"a\": 1, /* x */ \"b\": 2\n}\n", "a", "{\n  // loud\n  \"a\": 9, /* x */ \"b\": 2\n}\n"),
        // The last of a repeated key counts.
        (#"{"a": 1, "a": 2}"#, "a", #"{"a": 1, "a": 9}"#),
        // Adds after the last member, past the comment ending its line, with its indentation.
        ("{\n\t\"b\": 2 // two\n}", "a", "{\n\t\"b\": 2, // two\n\t\"a\": 9\n}"),
        ("{\n  \"b\": 2,\n}\n", "a", "{\n  \"b\": 2,\n  \"a\": 9\n}\n"),
        ("{\n  \"b\": 2 /* two */\n}", "a", "{\n  \"b\": 2, /* two */\n  \"a\": 9\n}"),
        (#"{"b": 2}"#, "a", #"{"b": 2, "a": 9}"#),
        (#"{"b": 2,}"#, "a", #"{"b": 2, "a": 9,}"#),
        // An empty object.
        ("{}", "a", "{\n    \"a\": 9\n}"),
        ("// mine\n{\n}\n", "a", "// mine\n{\n    \"a\": 9\n}\n"),
        ("{ // only a comment\n}", "a", "{ // only a comment\n    \"a\": 9\n}"),
        // No object yet.
        ("", "a", "{\n    \"a\": 9\n}\n"),
        ("// settings", "a", "// settings\n{\n    \"a\": 9\n}\n"),
    ])
    func setsKeepingTheRest(text: String, key: String, expected: String) throws {
        let edited = try JSONCDocument(parsing: text).setting(key, to: "9", in: text)
        #expect(edited == expected)
        #expect(try JSONCDocument(parsing: edited).values[key] == .int(9))
    }

    @Test(arguments: [
        // Its line goes, the comments around it stay.
        ("{\n  // one\n  \"a\": 1,\n  \"b\": 2\n}\n", "{\n  // one\n  \"b\": 2\n}\n"),
        ("{\r\n  \"a\": 1,\r\n  \"b\": 2\r\n}", "{\r\n  \"b\": 2\r\n}"),
        // The last member: the comma before it goes.
        ("{\n  \"b\": 2,\n  \"a\": [\n    1\n  ]\n}", "{\n  \"b\": 2\n}"),
        (#"{"b": 2, "a": 1}"#, #"{"b": 2}"#),
        ("{\n  \"b\": 2, // two\n  \"a\": 1\n}", "{\n  \"b\": 2, // two\n}"),
        // On a line with others, or followed by a comment.
        (#"{"a": 1, "b": 2}"#, #"{"b": 2}"#),
        ("{\n  \"a\": 1, // one\n  \"b\": 2\n}", "{\n  // one\n  \"b\": 2\n}"),
        // A comment before its comma stays; the comma goes.
        (#"{"a": [1] /* old */, "b": true}"#, #"{ /* old */ "b": true}"#),
        ("{\"a\": [1] // old\n, \"b\": true}", "{ // old\n \"b\": true}"),
        // Every member of a repeated key; the only one.
        (#"{"a": 1, "b": 2, "a": 3}"#, #"{"b": 2}"#),
        ("{\n  \"a\": 1\n}", "{\n}"),
        (#"{"b": 2}"#, #"{"b": 2}"#),
    ])
    func removesKeepingTheRest(text: String, expected: String) throws {
        let edited = try JSONCDocument(parsing: text).removing("a", in: text)
        #expect(edited == expected)
        #expect(try JSONCDocument(parsing: edited).values["a"] == nil)
    }

    @Test func literalsReadBack() throws {
        let values: [PropertyValue] = [
            .bool(true), .int(-3), .double(80), .double(1.25), .double(0.1), .string("a\"\\\n\u{1}é"), .null,
            .array([]), .array([.string("dev.lanstar.flow.libass"), .string("a\"b")]), .object([:]),
            .array([.object(["type": .string("a"), "bypass": .bool(false)]), .object(["type": .string("b"), "list": .array([.int(1)])])]),
        ]
        for value in values {
            let literal = try #require(JSONCDocument.literal(value))
            let read = try JSONCDocument(parsing: "{\"k\": \(literal)}").values["k"].map(PropertyValue.init)
            #expect(read == (value == .double(80) ? .int(80) : value), "\(literal)")
        }
        #expect(JSONCDocument.literal(.double(.nan)) == nil)
        #expect(JSONCDocument.literal(.object(["e": .error(PlayerError(.internal))])) == nil)
    }

    /// One object per line, a level deeper than the member in the file's indentation, so a list of nodes stays readable.
    @Test func writesAnArrayOfObjectsOnePerLine() throws {
        let nodes = PropertyValue.array([.object(["type": .string("a"), "bypass": .bool(false)]), .object(["type": .string("b")])])
        let literal = try #require(JSONCDocument.literal(nodes))
        #expect(literal == "[\n    {\"type\": \"a\", \"bypass\": false},\n    {\"type\": \"b\"}\n]")
        let added = try JSONCDocument(parsing: "{\n  \"n\": 1\n}\n").setting("m", to: literal, in: "{\n  \"n\": 1\n}\n")
        #expect(added == "{\n  \"n\": 1,\n  \"m\": [\n    {\"type\": \"a\", \"bypass\": false},\n    {\"type\": \"b\"}\n  ]\n}\n")
        let tabbed = try JSONCDocument(parsing: "{\n\t\"n\": 1\n}").setting("m", to: literal, in: "{\n\t\"n\": 1\n}")
        #expect(tabbed == "{\n\t\"n\": 1,\n\t\"m\": [\n\t\t{\"type\": \"a\", \"bypass\": false},\n\t\t{\"type\": \"b\"}\n\t]\n}")
        let replaced = try JSONCDocument(parsing: added).setting("m", to: "[]", in: added)
        #expect(replaced == "{\n  \"n\": 1,\n  \"m\": []\n}\n")
        let created = try JSONCDocument(parsing: "").setting("m", to: literal, in: "")
        #expect(created == "{\n    \"m\": [\n        {\"type\": \"a\", \"bypass\": false},\n        {\"type\": \"b\"}\n    ]\n}\n")
        #expect(try JSONCDocument(parsing: created).values["m"].map(PropertyValue.init) == nodes)
    }

    @Test func replacesAnArrayValue() throws {
        let text = "{\n    \"m\": [\"a\", // first\n          \"b\"],\n    \"n\": 1\n}\n"
        let literal = try #require(JSONCDocument.literal(.array([.string("c")])))
        let edited = try JSONCDocument(parsing: text).setting("m", to: literal, in: text)
        #expect(edited == "{\n    \"m\": [\"c\"],\n    \"n\": 1\n}\n")
    }
}
