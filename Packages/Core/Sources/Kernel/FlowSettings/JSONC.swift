/// A JSON document that allows `//` and `/* */` comments and trailing commas, as settings.json does
/// (docs/settings.md#settingsjson). Keeps the byte range of each top-level member, so edits can keep the rest of the
/// text, comments included.
struct JSONCDocument {
    enum Value: Equatable {
        case null
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case array([Value])
        /// Members in file order; a repeated key appears each time.
        case object([Member])
    }

    struct Member: Equatable {
        var key: String
        var value: Value
        /// UTF-8 offsets in the text.
        var keyStart: Int
        var valueRange: Range<Int>
        /// Of each element of an array value.
        var elementRanges: [Range<Int>] = []
    }

    struct SyntaxError: Error, Equatable {
        /// 1-based; the column counts characters.
        var line: Int
        var column: Int
        var detail: String
    }

    /// Top-level members in file order; a repeated key appears each time, the last one counts.
    let members: [Member]
    /// UTF-8 offsets of the top-level braces; `nil` for a text of only comments and white space.
    let braces: (open: Int, close: Int)?

    init(parsing text: String) throws(SyntaxError) {
        var parser = Parser(bytes: Array(text.utf8))
        do {
            (members, braces) = try parser.document()
        } catch {
            throw parser.error(error)
        }
    }

    /// Members by key, the last of a repeated key.
    var values: [String: Value] {
        Dictionary(members.map { ($0.key, $0.value) }) { _, last in last }
    }
}

private struct ParseFailure: Error {
    var offset: Int
    var detail: String
}

private struct Parser {
    let bytes: [UInt8]
    var index = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
        // UTF-8 byte order mark.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
    }

    mutating func document() throws(ParseFailure) -> ([JSONCDocument.Member], (open: Int, close: Int)?) {
        try skipTrivia()
        guard index < bytes.count else { return ([], nil) }
        guard bytes[index] == UInt8(ascii: "{") else { throw fail("expected “{”") }
        let open = index
        let members = try object()
        let close = index - 1
        try skipTrivia()
        guard index == bytes.count else { throw fail("unexpected text after the closing “}”") }
        return (members, (open, close))
    }

    func error(_ failure: ParseFailure) -> JSONCDocument.SyntaxError {
        let prefix = bytes[..<min(failure.offset, bytes.count)]
        let lineStart = prefix.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let line = prefix.count { $0 == UInt8(ascii: "\n") } + 1
        let column = String(decoding: bytes[lineStart..<prefix.endIndex], as: UTF8.self).count + 1
        return JSONCDocument.SyntaxError(line: line, column: column, detail: failure.detail)
    }

    private func fail(_ detail: String) -> ParseFailure {
        ParseFailure(offset: index, detail: detail)
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    /// Parses from `{` through `}`; returns the members.
    private mutating func object() throws(ParseFailure) -> [JSONCDocument.Member] {
        index += 1
        var members: [JSONCDocument.Member] = []
        try skipTrivia()
        while current != UInt8(ascii: "}") {
            guard current == UInt8(ascii: "\"") else { throw fail(members.isEmpty ? "expected a key or “}”" : "expected a key") }
            let keyStart = index
            let key = try string()
            try skipTrivia()
            guard current == UInt8(ascii: ":") else { throw fail("expected “:” after the key") }
            index += 1
            try skipTrivia()
            let valueStart = index
            let value: JSONCDocument.Value
            var elementRanges: [Range<Int>] = []
            if current == UInt8(ascii: "[") {
                let elements = try array()
                value = .array(elements.map(\.value))
                elementRanges = elements.map(\.range)
            } else {
                value = try self.value()
            }
            members.append(JSONCDocument.Member(
                key: key, value: value, keyStart: keyStart, valueRange: valueStart..<index, elementRanges: elementRanges
            ))
            try skipTrivia()
            guard try separator(closing: UInt8(ascii: "}")) else { break }
        }
        index += 1
        return members
    }

    /// Parses from `[` through `]`; returns the elements and their ranges.
    private mutating func array() throws(ParseFailure) -> [(value: JSONCDocument.Value, range: Range<Int>)] {
        index += 1
        try skipTrivia()
        var elements: [(value: JSONCDocument.Value, range: Range<Int>)] = []
        while current != UInt8(ascii: "]") {
            let start = index
            let element = try value()
            elements.append((element, start..<index))
            try skipTrivia()
            guard try separator(closing: UInt8(ascii: "]")) else { break }
        }
        index += 1
        return elements
    }

    /// After an element: consumes a `,` and the trivia after it; `false` at the closing bracket, which stays.
    private mutating func separator(closing: UInt8) throws(ParseFailure) -> Bool {
        switch current {
        case UInt8(ascii: ","):
            index += 1
            try skipTrivia()
            return current != closing
        case closing:
            return false
        default:
            throw fail(closing == UInt8(ascii: "}") ? "expected “,” or “}”" : "expected “,” or “]”")
        }
    }

    private mutating func value() throws(ParseFailure) -> JSONCDocument.Value {
        guard let byte = current else { throw fail("expected a value") }
        switch byte {
        case UInt8(ascii: "\""): return try .string(string())
        case UInt8(ascii: "{"):
            return try .object(object())
        case UInt8(ascii: "["):
            return try .array(array().map(\.value))
        case UInt8(ascii: "t"): return try literal("true", .bool(true))
        case UInt8(ascii: "f"): return try literal("false", .bool(false))
        case UInt8(ascii: "n"): return try literal("null", .null)
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number()
        default: throw fail("expected a value")
        }
    }

    private mutating func literal(_ word: String, _ value: JSONCDocument.Value) throws(ParseFailure) -> JSONCDocument.Value {
        let word = Array(word.utf8)
        guard bytes[index...].starts(with: word) else { throw fail("expected a value") }
        index += word.count
        return value
    }

    private mutating func number() throws(ParseFailure) -> JSONCDocument.Value {
        let start = index
        var isIntegral = true
        if current == UInt8(ascii: "-") { index += 1 }
        // No leading zeros, as in JSON.
        if current == UInt8(ascii: "0") {
            index += 1
        } else {
            guard digits() > 0 else { throw fail("invalid number") }
        }
        if current == UInt8(ascii: ".") {
            index += 1
            isIntegral = false
            guard digits() > 0 else { throw fail("invalid number") }
        }
        if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
            index += 1
            isIntegral = false
            if current == UInt8(ascii: "+") || current == UInt8(ascii: "-") { index += 1 }
            guard digits() > 0 else { throw fail("invalid number") }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if isIntegral, let value = Int(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else {
            index = start
            throw fail("invalid number")
        }
        return .double(value)
    }

    private mutating func digits() -> Int {
        let start = index
        while let byte = current, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) {
            index += 1
        }
        return index - start
    }

    private mutating func string() throws(ParseFailure) -> String {
        let start = index
        index += 1
        var scalars = String.UnicodeScalarView()
        var run = index
        func flush(_ end: Int) {
            scalars.append(contentsOf: String(decoding: bytes[run..<end], as: UTF8.self).unicodeScalars)
        }
        while true {
            guard let byte = current, byte != UInt8(ascii: "\n") else {
                index = start
                throw fail("unterminated string")
            }
            switch byte {
            case UInt8(ascii: "\""):
                flush(index)
                index += 1
                return String(scalars)
            case UInt8(ascii: "\\"):
                flush(index)
                let backslash = index
                index += 1
                do {
                    try scalars.append(escape())
                } catch {
                    index = backslash
                    throw fail("invalid escape")
                }
                run = index
            case ..<0x20:
                throw fail("control character in a string")
            default:
                index += 1
            }
        }
    }

    /// After the backslash; the caller reports failures at the backslash.
    private mutating func escape() throws(ParseFailure) -> Unicode.Scalar {
        guard let byte = current else { throw fail("invalid escape") }
        index += 1
        switch byte {
        case UInt8(ascii: "\""): return "\""
        case UInt8(ascii: "\\"): return "\\"
        case UInt8(ascii: "/"): return "/"
        case UInt8(ascii: "b"): return "\u{8}"
        case UInt8(ascii: "f"): return "\u{C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"):
            let high = try hex4()
            guard (0xD800...0xDBFF).contains(high) else {
                guard let scalar = Unicode.Scalar(high) else { throw fail("invalid escape") }
                return scalar
            }
            guard bytes[index...].starts(with: Array(#"\u"#.utf8)) else { throw fail("invalid escape") }
            index += 2
            let low = try hex4()
            guard (0xDC00...0xDFFF).contains(low),
                  let scalar = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)) else { throw fail("invalid escape") }
            return scalar
        default:
            throw fail("invalid escape")
        }
    }

    private mutating func hex4() throws(ParseFailure) -> UInt32 {
        guard index + 4 <= bytes.count else { throw fail("invalid escape") }
        var value: UInt32 = 0
        for byte in bytes[index..<index + 4] {
            let digit: UInt8 = switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
            default: throw fail("invalid escape")
            }
            value = value << 4 | UInt32(digit)
        }
        index += 4
        return value
    }

    private mutating func skipTrivia() throws(ParseFailure) {
        while let byte = current {
            switch byte {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"):
                index += 1
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/"):
                while let byte = current, byte != UInt8(ascii: "\n") {
                    index += 1
                }
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "*"):
                let start = index
                index += 2
                while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
                    index += 1
                }
                guard index + 1 < bytes.count else {
                    index = start
                    throw fail("unterminated comment")
                }
                index += 2
            default:
                return
            }
        }
    }
}
