public import FlowPlayerAPI

/// An input.conf file as lines, with where each line's key and command are, so the file can be edited in place
/// (docs/settings.md#inputconf). A comment starts at an unquoted word beginning with `#`; a key never does.
public struct InputConfDocument: Sendable {
    public struct Line: Sendable {
        /// The line with its line break, if any.
        public var range: Range<String.Index>
        /// The key's word; `nil` for a blank or comment line.
        public var key: Range<String.Index>?
        /// From the command's first word to its last, before any comment.
        public var command: Range<String.Index>?
        /// `nil` for a blank or comment line, or one that does not parse.
        public var binding: InputBinding?
    }

    public let text: String
    public let lines: [Line]

    public init(parsing text: String) {
        self.text = text
        var lines: [Line] = []
        var start = text.startIndex
        while start < text.endIndex {
            let lineBreak = text[start...].firstIndex(where: \.isNewline)
            let end = lineBreak.map { text.index(after: $0) } ?? text.endIndex
            lines.append(Self.line(text[start..<(lineBreak ?? end)], range: start..<end))
            start = end
        }
        self.lines = lines
    }

    /// 1-based numbers of the lines with words that are not a binding.
    public var invalidLines: [Int] {
        lines.indices.filter { lines[$0].key != nil && lines[$0].binding == nil }.map { $0 + 1 }
    }

    private static func line(_ content: Substring, range: Range<String.Index>) -> Line {
        // The key as written, as `InputBinding(parsing:)` reads it; the command's words may be quoted.
        guard let start = content.firstIndex(where: { !$0.isWhitespace }), content[start] != "#" else { return Line(range: range) }
        let end = content[start...].firstIndex(where: \.isWhitespace) ?? content.endIndex
        guard let words = InputCommand.words(in: content[end...]), let first = words.first, let last = words.last else {
            return Line(range: range, key: start..<end, command: nil, binding: nil)
        }
        // From these words: `InputBinding(parsing:)` would split the line again.
        let binding = KeyChord(parsing: String(content[start..<end])).map {
            InputBinding($0, InputCommand(first.text, words.dropFirst().map(\.text)))
        }
        return Line(range: range, key: start..<end, command: first.range.lowerBound..<last.range.upperBound, binding: binding)
    }
}

extension InputConfDocument.Line {
    init(range: Range<String.Index>) {
        self.init(range: range, key: nil, command: nil, binding: nil)
    }
}
