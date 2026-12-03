public import FlowPlayerAPI

/// An input.conf file as lines, with where each line's key and command are, so the file can be edited in place
/// (docs/settings.md#inputconf). A comment starts at a word beginning with `#`; a key never does.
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
        var words: [Range<String.Index>] = []
        var index = content.startIndex
        while let start = content[index...].firstIndex(where: { !$0.isWhitespace }) {
            guard content[start] != "#" else { break }
            let end = content[start...].firstIndex(where: \.isWhitespace) ?? content.endIndex
            words.append(start..<end)
            index = end
        }
        guard let key = words.first else { return Line(range: range) }
        let command = words.count > 1 ? words[1].lowerBound..<words[words.count - 1].upperBound : nil
        let binding = InputBinding(parsing: words.map { String(content[$0]) }.joined(separator: " "))
        return Line(range: range, key: key, command: command, binding: binding)
    }
}

extension InputConfDocument.Line {
    init(range: Range<String.Index>) {
        self.init(range: range, key: nil, command: nil, binding: nil)
    }
}
