import FlowPlayerAPI

extension JSONCDocument {
    /// `text`, which parsed as this document, with `key` set to `literal` (from `literal(_:)`) and everything else kept,
    /// comments included: replaces the value of the key's last member, else adds a member after the last one with its
    /// indentation, or creates the object. Lines after the literal's first go under the member's indentation, one level
    /// being the member's indentation.
    func setting(_ key: String, to literal: String, in text: String) -> String {
        var bytes = Array(text.utf8)
        func memberText(indentedBy indent: String) -> String {
            Self.quoted(key) + ": " + Self.indented(literal, by: indent)
        }
        if let existing = members.last(where: { $0.key == key }) {
            let indent = Self.indentation(of: existing.keyStart, in: bytes) ?? ""
            bytes.replaceSubrange(existing.valueRange, with: Self.indented(literal, by: indent).utf8)
        } else if let last = members.last {
            let indent = Self.indentation(of: last.keyStart, in: bytes) ?? Self.defaultIndent
            let member = memberText(indentedBy: indent)
            var end = last.valueRange.upperBound
            Self.skipSpaces(&end, in: bytes)
            let hasComma = end < bytes.count && bytes[end] == UInt8(ascii: ",")
            if hasComma {
                end += 1
                Self.skipSpaces(&end, in: bytes)
            }
            if let lineEnd = Self.lineEnd(from: end, in: bytes) {
                // After a comment that ends the line, so the comment stays with its member.
                bytes.insert(contentsOf: ("\n" + indent + member).utf8, at: lineEnd)
                if !hasComma { bytes.insert(UInt8(ascii: ","), at: last.valueRange.upperBound) }
            } else if hasComma {
                bytes.insert(contentsOf: (" " + member + ",").utf8, at: end)
            } else {
                bytes.insert(contentsOf: (", " + member).utf8, at: last.valueRange.upperBound)
            }
        } else if let (open, close) = braces {
            let member = memberText(indentedBy: Self.defaultIndent)
            let interior = bytes[(open + 1)..<close]
            if interior.allSatisfy({ [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains($0) }) {
                bytes.replaceSubrange((open + 1)..<close, with: ("\n" + Self.defaultIndent + member + "\n").utf8)
            } else if let lineStart = Self.lineStart(of: close, in: bytes) {
                bytes.insert(contentsOf: (Self.defaultIndent + member + "\n").utf8, at: lineStart)
            } else {
                bytes.insert(contentsOf: ("\n" + Self.defaultIndent + member + "\n").utf8, at: close)
            }
        } else {
            // Only comments or nothing: the object goes after them.
            let separator = bytes.isEmpty || bytes.last == UInt8(ascii: "\n") ? "" : "\n"
            bytes.append(contentsOf: (separator + "{\n" + Self.defaultIndent + memberText(indentedBy: Self.defaultIndent) + "\n}\n").utf8)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `text`, which parsed as this document, without any member of `key`, each with the comma after it, or for the
    /// last member the comma before it; a line it leaves blank goes too, comments stay.
    func removing(_ key: String, in text: String) -> String {
        var bytes = Array(text.utf8)
        for member in members.reversed() where member.key == key {
            var start = member.keyStart
            var end = member.valueRange.upperBound
            Self.skipSpaces(&end, in: bytes)
            if end < bytes.count, bytes[end] == UInt8(ascii: ",") {
                end += 1
                Self.skipSpaces(&end, in: bytes)
            } else if let comma = Self.comma(before: start, in: bytes) {
                bytes.removeSubrange(comma..<member.valueRange.upperBound)
                continue
            } else if let comma = Self.comma(after: end, in: bytes) {
                // A comment before its comma: without the comma, `{ /* c */, …` would not parse.
                bytes.remove(at: comma)
                bytes.removeSubrange(start..<member.valueRange.upperBound)
                continue
            }
            if let lineStart = Self.lineStart(of: start, in: bytes), let lineEnd = Self.lineBreakEnd(at: end, in: bytes) {
                start = lineStart
                end = lineEnd
            }
            bytes.removeSubrange(start..<end)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The offset of a comma before `index` with only white space between.
    private static func comma(before index: Int, in bytes: [UInt8]) -> Int? {
        var index = index
        while index > 0, [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n")].contains(bytes[index - 1]) {
            index -= 1
        }
        return index > 0 && bytes[index - 1] == UInt8(ascii: ",") ? index - 1 : nil
    }

    /// The offset of a comma at or after `index` with only white space and comments between.
    private static func comma(after index: Int, in bytes: [UInt8]) -> Int? {
        var index = index
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: ","):
                return index
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"):
                index += 1
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/"):
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") {
                    index += 1
                }
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "*"):
                index += 2
                while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
                    index += 1
                }
                index += 2
            default:
                return nil
            }
        }
        return nil
    }

    /// The offset after the line break at `index`, if one is there.
    private static func lineBreakEnd(at index: Int, in bytes: [UInt8]) -> Int? {
        if index < bytes.count, bytes[index] == UInt8(ascii: "\n") { return index + 1 }
        if index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\r"), bytes[index + 1] == UInt8(ascii: "\n") { return index + 2 }
        return nil
    }

    private static let defaultIndent = "    "

    /// `literal`'s lines after the first under `indent`, its levels (`defaultIndent` each) in the file's unit: a
    /// top-level member's indentation is one level.
    private static func indented(_ literal: String, by indent: String) -> String {
        let unit = indent.isEmpty ? defaultIndent : indent
        let lines = literal.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { index, line in
            guard index > 0 else { return String(line) }
            var rest = line
            var levels = 0
            while rest.hasPrefix(defaultIndent) {
                rest = rest.dropFirst(defaultIndent.count)
                levels += 1
            }
            return indent + String(repeating: unit, count: levels) + rest
        }
        return lines.joined(separator: "\n")
    }

    /// `value` as a JSON literal; integral numbers without a fraction, objects and arrays on one line but an array of
    /// objects, which has one per line. `nil` for values settings never hold.
    static func literal(_ value: PropertyValue) -> String? {
        switch value {
        case .null: "null"
        case .bool(let value): value ? "true" : "false"
        case .int(let value): String(value)
        case .double(let value) where value.isFinite && value == value.rounded() && abs(value) < 1e15: String(Int(value))
        case .double(let value) where value.isFinite: String(value)
        case .string(let value): quoted(value)
        case .array(let values): arrayLiteral(values)
        case .object(let object): objectLiteral(object)
        case .double, .time, .error, .size, .track, .module, .nodeType: nil
        }
    }

    private static func arrayLiteral(_ values: [PropertyValue]) -> String? {
        var elements: [String] = []
        for value in values {
            guard let element = literal(value) else { return nil }
            elements.append(element)
        }
        let hasObjects = values.contains { if case .object = $0 { true } else { false } }
        guard hasObjects else { return "[" + elements.joined(separator: ", ") + "]" }
        // Not `replacing(_:with:)`: it links libswift_StringProcessing into the app.
        let lines = elements.map {
            defaultIndent + $0.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\n" + defaultIndent)
        }
        return "[\n" + lines.joined(separator: ",\n") + "\n]"
    }

    private static func objectLiteral(_ object: PropertyObject) -> String? {
        var members: [String] = []
        for (key, value) in object.members {
            guard let literal = literal(value) else { return nil }
            members.append(quoted(key) + ": " + literal)
        }
        return "{" + members.joined(separator: ", ") + "}"
    }

    /// A JSON string literal.
    static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case ..<" ": result += "\\u" + String(repeating: "0", count: 4 - String(scalar.value, radix: 16).count) + String(scalar.value, radix: 16)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    private static func skipSpaces(_ index: inout Int, in bytes: [UInt8]) {
        while index < bytes.count, bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "\t") {
            index += 1
        }
    }

    /// The offset of the newline ending the line, if only a comment follows `index` on it.
    private static func lineEnd(from index: Int, in bytes: [UInt8]) -> Int? {
        var index = index
        while true {
            if index == bytes.count { return nil }
            switch bytes[index] {
            case UInt8(ascii: "\n"):
                return index
            case UInt8(ascii: "\r") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "\n"):
                return index
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "/"):
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") {
                    index += 1
                }
                if index > 0, bytes[index - 1] == UInt8(ascii: "\r") { index -= 1 }
                return index < bytes.count ? index : nil
            case UInt8(ascii: "/") where index + 1 < bytes.count && bytes[index + 1] == UInt8(ascii: "*"):
                index += 2
                while index + 1 < bytes.count, !(bytes[index] == UInt8(ascii: "*") && bytes[index + 1] == UInt8(ascii: "/")) {
                    if bytes[index] == UInt8(ascii: "\n") { return nil }
                    index += 1
                }
                index += 2
                skipSpaces(&index, in: bytes)
            default:
                return nil
            }
        }
    }

    /// The start of the line holding `index`, if only spaces precede it there.
    private static func lineStart(of index: Int, in bytes: [UInt8]) -> Int? {
        var start = index
        while start > 0, bytes[start - 1] == UInt8(ascii: " ") || bytes[start - 1] == UInt8(ascii: "\t") {
            start -= 1
        }
        return start == 0 || bytes[start - 1] == UInt8(ascii: "\n") ? start : nil
    }

    /// The spaces before `index` on its line, if nothing else precedes it.
    private static func indentation(of index: Int, in bytes: [UInt8]) -> String? {
        lineStart(of: index, in: bytes).map { String(decoding: bytes[$0..<index], as: UTF8.self) }
    }
}
