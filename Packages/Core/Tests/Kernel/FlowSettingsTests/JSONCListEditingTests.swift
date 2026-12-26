@testable import FlowSettings
import FlowPlayerAPI
import FlowSettingsAPI
import Testing

/// Editing an array of objects keeps each entry's text and comments with it.
struct JSONCListEditingTests {
    /// One entry per line, as Flow writes them, with a hand's comments.
    static let commented = """
    {
        // Mine
        "m": [ // the nodes
            // Faces
            {"type": "a", /* odd */ "x": "bad"}, // first
            // {"type": "off"},
            {
                "type": "b" // second
            },
            {"type": "c"} // third
            // {"type": "later"}
        ],
        "n": 1
    }

    """

    static func edit(_ text: String, _ entries: [SettingsListEntry]) throws -> String {
        try #require(JSONCDocument(parsing: text).settingList("m", to: entries, in: text))
    }

    static func types(_ text: String) throws -> [String] {
        let value = try #require(JSONCDocument(parsing: text).values["m"])
        let objects = try #require([PropertyObject](propertyValue: PropertyValue(value)))
        return objects.compactMap { String(propertyValue: $0["type"] ?? .null) }
    }

    /// Only the member changes, or is added after the entry's last.
    @Test func changesOnlyTheMember() throws {
        let one = try Self.edit(Self.commented, [.kept(0, changes: ["bypass": .bool(true)]), .kept(1, changes: ["type": .string("B")]), .kept(2)])
        #expect(one == Self.commented
            .replacing(#""x": "bad"}"#, with: #""x": "bad", "bypass": true}"#)
            .replacing(#""type": "b""#, with: #""type": "B""#))
        #expect(try Self.edit(Self.commented, [.kept(0), .kept(1), .kept(2)]) == Self.commented)
    }

    /// An entry moves with the comments above it and on its line.
    @Test func movesCommentsWithTheirEntry() throws {
        #expect(try Self.edit(Self.commented, [.kept(1), .kept(2), .kept(0)]) == """
        {
            // Mine
            "m": [ // the nodes
                // {"type": "off"},
                {
                    "type": "b" // second
                },
                {"type": "c"}, // third
                // Faces
                {"type": "a", /* odd */ "x": "bad"} // first
                // {"type": "later"}
            ],
            "n": 1
        }

        """)
    }

    /// As for a member removed, its line goes and the comments stay.
    @Test func removingKeepsComments() throws {
        #expect(try Self.edit(Self.commented, [.kept(1)]) == """
        {
            // Mine
            "m": [ // the nodes
                // Faces
                // first
                // {"type": "off"},
                {
                    "type": "b" // second
                }
                // third
                // {"type": "later"}
            ],
            "n": 1
        }

        """)
    }

    @Test(arguments: [
        // On the last entry's indentation, before what follows it.
        (commented, commented.replacing(#"{"type": "c"} // third"#, with: "{\"type\": \"c\"}, // third\n        {\"type\": \"z\"}")),
        ("{\n  \"m\": [\n    {\"type\": \"a\"},\n  ]\n}", "{\n  \"m\": [\n    {\"type\": \"a\"},\n    {\"type\": \"z\"},\n  ]\n}"),
        // On the line of the others.
        (#"{"m": [{"type": "a"}]}"#, #"{"m": [{"type": "a"}, {"type": "z"}]}"#),
        // The first one, one per line; past a comment.
        ("{\n  \"m\": []\n}", "{\n  \"m\": [\n    {\"type\": \"z\"}\n  ]\n}"),
        ("{\n  \"n\": 1\n}", "{\n  \"n\": 1,\n  \"m\": [\n    {\"type\": \"z\"}\n  ]\n}"),
        ("{\n  \"m\": [ // none\n    // {\"type\": \"a\"}\n  ]\n}", "{\n  \"m\": [ // none\n    {\"type\": \"z\"}\n    // {\"type\": \"a\"}\n  ]\n}"),
    ])
    func appends(text: String, expected: String) throws {
        let document = try JSONCDocument(parsing: text)
        let count = document.members.last { $0.key == "m" }?.elementRanges.count ?? 0
        #expect(try Self.edit(text, (0..<count).map { .kept($0) } + [.new(["type": .string("z")])]) == expected)
    }

    @Test func removingTheLastLeavesAnEmptyArray() throws {
        #expect(try Self.edit("{\n  \"m\": [\n    {\"type\": \"a\"}\n  ]\n}", []) == "{\n  \"m\": []\n}")
        #expect(try Self.edit(#"{"m": [{"type": "a"}, {"type": "b"}]}"#, [.kept(1)]) == #"{"m": [{"type": "b"}]}"#)
    }

    @Test func refusesEntriesTheArrayLacks() throws {
        for entries: [SettingsListEntry] in [[.kept(3)], [.kept(0), .kept(0)], [.new(["x": .double(.nan)])]] {
            #expect(try JSONCDocument(parsing: Self.commented).settingList("m", to: entries, in: Self.commented) == nil)
        }
        #expect(try JSONCDocument(parsing: "{}").settingList("m", to: [.kept(0)], in: "{}") == nil)
    }

    /// Every order and subset, with an entry added and one changed, of layouts a hand may write: it parses to those
    /// entries, and no comment is lost.
    @Test(arguments: [
        // Without the comments inside the entries, which go with one removed.
        commented.replacing(" /* odd */", with: "").replacing(" // second", with: ""),
        #"{"m": [{"type": "a"}, {"type": "b"},{"type": "c"}]}"#,
        #"{"m": [ {"type": "a"} /* 1 */, /* 2 */ {"type": "b"}, {"type": "c"} /* 3 */ ]}"#,
        "{\"m\": [{\"type\": \"a\"}, {\"type\": \"b\"}, // 1\n  {\"type\": \"c\"} // 2\n]}",
        "{\"m\": [{\"type\": \"a\"} // 1\n  , {\"type\": \"b\"} // 2\n  // 3\n  , {\"type\": \"c\"}, // 4\n]}",
        "{\"m\": [ // 1\n{\"type\": \"a\"}, /* 2\n 3 */ {\"type\": \"b\"}, /* 4 */ // 5\n\n{\"type\": \"c\"}]}",
        "{\r\n\t\"m\": [\r\n\t\t{\"type\": \"a\"}, // 1\r\n\t\t// 2\r\n\t\t{\"type\": \"b\"},\r\n\t\t{\"type\": \"c\"},\r\n\t], // 3\r\n}",
    ])
    func everyArrangementParses(text: String) throws {
        func arrangements(_ rest: [Int]) -> [[Int]] {
            [[]] + rest.flatMap { first in arrangements(rest.filter { $0 != first }).map { [first] + $0 } }
        }
        let names = ["a", "b", "c"]
        let comments = Self.comments(in: text)
        for rows in arrangements([0, 1, 2]) {
            for adds in [false, true] {
                var entries = rows.map { SettingsListEntry.kept($0) }
                if let first = rows.first { entries[0] = .kept(first, changes: ["on": .bool(true)]) }
                if adds { entries.append(.new(["type": .string("z")])) }
                let edited = try Self.edit(text, entries)
                #expect((try? Self.types(edited)) == rows.map { names[$0] } + (adds ? ["z"] : []), "\(rows) \(edited)")
                #expect(Self.comments(in: edited) == comments, "\(rows) \(edited)")
            }
        }
    }

    /// The text's comments, sorted; its strings hold no slash.
    static func comments(in text: String) -> [String] {
        var comments: [String] = []
        var rest = text[...]
        while let start = rest.firstIndex(of: "/") {
            rest = rest[start...]
            let isLine = rest.hasPrefix("//")
            let end = isLine
                ? rest.firstIndex(where: \.isNewline) ?? rest.endIndex
                : rest.dropFirst(2).firstRange(of: "*/")?.upperBound ?? rest.endIndex
            comments.append(String(rest[..<end]))
            rest = rest[end...]
        }
        return comments.sorted()
    }
}
