import FlowPlayerAPI
import FlowSettingsAPI

extension JSONCDocument {
    /// `text`, which parsed as this document, with the array of objects `key` made of `entries`. An entry kept brings its
    /// text along: the comments on the lines above it and after it on its line, and every member but its changes. The
    /// comments of one left out stay in its place. `nil` if `entries` hold an index the array lacks or a value settings
    /// never hold.
    func settingList(_ key: String, to entries: [SettingsListEntry], in text: String) -> String? {
        let bytes = Array(text.utf8)
        guard let member = members.last(where: { $0.key == key }), case .array = member.value,
              let array = ListText(member, in: bytes), !array.isBlank else {
            // Nothing to keep.
            var objects: [PropertyValue] = []
            for entry in entries {
                guard case .new(let object) = entry else { return nil }
                objects.append(.object(object))
            }
            return Self.literal(.array(objects)).map { setting(key, to: $0, in: text) }
        }
        guard let interior = array.interior(of: entries) else { return nil }
        var edited = bytes
        edited.replaceSubrange((member.valueRange.lowerBound + 1)..<(member.valueRange.upperBound - 1), with: interior)
        return String(decoding: edited, as: UTF8.self)
    }

    /// `text`, an object's, with `changes` to its members.
    fileprivate static func changing(_ text: String, _ changes: PropertyObject) -> String? {
        var text = text
        for (key, value) in changes.members {
            guard let literal = literal(value), let document = try? JSONCDocument(parsing: text) else { return nil }
            text = document.setting(key, to: literal, in: text)
        }
        return text
    }
}

/// The text between an array's brackets, cut into its elements, each with the white space and comments that go with it.
private struct ListText {
    private struct Element {
        /// White space and comments before it, from the end of the line the previous one ends on.
        var leading: [UInt8]
        var text: [UInt8]
        /// Between it and its comma.
        var beforeComma: [UInt8] = []
        var hasComma = false
        /// After its comma, or after it without one, if only a comment ends the line.
        var trailing: [UInt8] = []
    }

    /// The rest of the opening bracket's line, if nothing but a comment is on it.
    private var head: [UInt8] = []
    private var elements: [Element] = []
    private var tail: [UInt8] = []
    /// Where a new element goes: on a line of its own under this indentation, or after the others on theirs (`nil`).
    private let indent: [UInt8]?

    init?(_ member: JSONCDocument.Member, in bytes: [UInt8]) {
        let close = member.valueRange.upperBound - 1
        var position = member.valueRange.lowerBound + 1
        func restOfLine(from start: Int) -> Int? {
            var start = start
            JSONCDocument.skipSpaces(&start, in: bytes)
            return JSONCDocument.lineEnd(from: start, in: bytes)
        }
        if let last = member.elementRanges.last {
            indent = JSONCDocument.indentation(of: last.lowerBound, in: bytes).map { Array($0.utf8) }
        } else {
            let outer = JSONCDocument.indentation(of: member.keyStart, in: bytes) ?? ""
            indent = Array((outer + (outer.isEmpty ? JSONCDocument.defaultIndent : outer)).utf8)
        }
        if let end = restOfLine(from: position) {
            head = Array(bytes[position..<end])
            position = end
        }
        for range in member.elementRanges {
            guard position <= range.lowerBound else { return nil }
            var element = Element(leading: Array(bytes[position..<range.lowerBound]), text: Array(bytes[range]))
            position = range.upperBound
            if let comma = JSONCDocument.comma(after: position, in: bytes) {
                element.beforeComma = Array(bytes[position..<comma])
                element.hasComma = true
                position = comma + 1
            }
            if let end = restOfLine(from: position) {
                element.trailing = Array(bytes[position..<end])
                position = end
            }
            elements.append(element)
        }
        guard position <= close else { return nil }
        tail = Array(bytes[position..<close])
    }

    /// Neither elements nor comments.
    var isBlank: Bool {
        elements.isEmpty && Self.isBlank(head) && Self.isBlank(tail)
    }

    func interior(of entries: [SettingsListEntry]) -> [UInt8]? {
        var output = Output(head, breakIndent: indent ?? [])
        var left = Set(elements.indices)
        for case .kept(let index, _) in entries {
            guard left.remove(index) != nil else { return nil }
        }
        let endsWithComma = elements.last?.hasComma == true
        for (place, entry) in entries.enumerated() {
            let hasComma = place < entries.count - 1 || endsWithComma
            switch entry {
            case .kept(let index, let changes):
                var before = index
                while left.contains(before - 1) {
                    before -= 1
                }
                for removed in before..<index {
                    left.remove(removed)
                    output.append(comments(of: elements[removed]))
                }
                guard let text = JSONCDocument.changing(String(decoding: elements[index].text, as: UTF8.self), changes) else { return nil }
                append(index, as: Array(text.utf8), hasComma: hasComma, to: &output)
            case .new(let object):
                guard let text = JSONCDocument.literal(.object(object)) else { return nil }
                output.append(indent.map { [UInt8(ascii: "\n")] + $0 } ?? (output.isEmpty ? [] : [UInt8(ascii: " ")]))
                output.append(Array(text.utf8) + Self.comma(if: hasComma))
            }
        }
        for removed in left.sorted() {
            output.append(comments(of: elements[removed]))
        }
        output.append(tail)
        output.endLineComment()
        return entries.isEmpty && Self.isBlank(output.bytes) ? [] : output.bytes
    }

    /// The element at `index`, its own text now `text`, with its white space and comments.
    private func append(_ index: Int, as text: [UInt8], hasComma: Bool, to output: inout Output) {
        let element = elements[index]
        var leading = element.leading
        // On a line with others, the space between them, not one after the bracket.
        if leading.allSatisfy(Self.isSpace), (index == 0) != output.isEmpty {
            leading = output.isEmpty ? [] : [UInt8(ascii: " ")]
        }
        output.append(leading)
        output.append(text)
        output.append(Self.comma(if: hasComma && !element.hasComma))
        output.append(element.beforeComma)
        output.append(Self.comma(if: hasComma && element.hasComma))
        output.append(element.trailing)
    }

    private static func comma(if isNeeded: Bool) -> [UInt8] {
        isNeeded ? [UInt8(ascii: ",")] : []
    }

    /// What stays of an element left out: its comments, in its place.
    private func comments(of element: Element) -> [UInt8] {
        let trailing = Array((element.beforeComma + element.trailing).drop(while: Self.isSpace))
        let hasTrailing = !Self.isBlank(trailing)
        guard hasTrailing || !Self.isBlank(element.leading) else { return [] }
        if hasTrailing { return element.leading + trailing }
        return element.leading.reversed().drop(while: Self.isWhitespace).reversed()
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        isSpace(byte) || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    /// Of text outside elements: without a comment.
    private static func isBlank(_ bytes: [UInt8]) -> Bool {
        bytes.allSatisfy(isWhitespace)
    }

    /// Text put together from parts that were not beside each other: one after a `//` comment starts a line.
    private struct Output {
        private(set) var bytes: [UInt8] = []
        private let breakIndent: [UInt8]
        private var endsInLineComment = false

        init(_ head: [UInt8], breakIndent: [UInt8]) {
            self.breakIndent = breakIndent
            append(head)
        }

        var isEmpty: Bool { bytes.isEmpty }

        mutating func append(_ part: [UInt8]) {
            if endsInLineComment {
                // Spaces would only make the comment longer.
                guard let first = part.first(where: { !ListText.isSpace($0) }) else { return }
                if first != UInt8(ascii: "\n"), first != UInt8(ascii: "\r") { bytes += [UInt8(ascii: "\n")] + breakIndent }
            }
            bytes += part
            endsInLineComment = Self.endsInLineComment(part, inComment: endsInLineComment)
        }

        /// The closing bracket follows.
        mutating func endLineComment() {
            if endsInLineComment { append([UInt8(ascii: "\n")]) }
        }

        /// Whether `part`, white space and comments or an element, ends inside a `//` comment; one that starts in one
        /// starts with a line break or is all spaces.
        private static func endsInLineComment(_ part: [UInt8], inComment: Bool) -> Bool {
            var inComment = inComment
            var index = 0
            // An element ends in its brace.
            if part.last == UInt8(ascii: "}"), part.first == UInt8(ascii: "{") { return false }
            while index < part.count {
                let next = index + 1 < part.count ? part[index + 1] : 0
                if part[index] == UInt8(ascii: "\n") {
                    inComment = false
                } else if !inComment, part[index] == UInt8(ascii: "/"), next == UInt8(ascii: "/") {
                    inComment = true
                } else if !inComment, part[index] == UInt8(ascii: "/"), next == UInt8(ascii: "*") {
                    index += 2
                    while index + 1 < part.count, !(part[index] == UInt8(ascii: "*") && part[index + 1] == UInt8(ascii: "/")) {
                        index += 1
                    }
                    index += 1
                }
                index += 1
            }
            return inComment
        }
    }
}
