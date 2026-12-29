import FlowMedia

// Key bindings as data (mpv input.conf): a key and a command line (docs/architecture/player-api.md#key-bindings).

/// A key with modifiers, written as in mpv's input.conf: `SPACE`, `m`, `Ctrl+Shift+LEFT`, `Meta+o`.
public struct KeyChord: Sendable, Hashable {
    /// Named keys, upper case.
    public static let names = ["SPACE", "ENTER", "ESC", "TAB", "BS", "DEL", "LEFT", "RIGHT", "UP", "DOWN", "HOME", "END", "PGUP", "PGDWN"]

    /// One of `names`, or one character as typed: `M` is Shift+M.
    public var key: String
    public var control: Bool
    public var alt: Bool
    public var shift: Bool
    /// Command on macOS.
    public var meta: Bool

    public init(_ key: String, control: Bool = false, alt: Bool = false, shift: Bool = false, meta: Bool = false) {
        self.key = key
        self.control = control
        self.alt = alt
        self.shift = shift
        self.meta = meta
    }

    /// Names and modifiers are case-insensitive; a character is not.
    public init?(parsing text: String) {
        var modifiers = Substring(text)
        let key: Substring
        if modifiers.last == "+", modifiers.count == 1 || modifiers.dropLast().last == "+" {
            key = "+"
            modifiers = modifiers.dropLast(modifiers.count == 1 ? 1 : 2)
        } else if let plus = modifiers.lastIndex(of: "+") {
            key = modifiers[modifiers.index(after: plus)...]
            modifiers = modifiers[..<plus]
        } else {
            key = modifiers
            modifiers = ""
        }
        if key.count == 1, let character = key.first, !character.isWhitespace {
            self.init(String(key))
        } else if Self.names.contains(key.uppercased()) {
            self.init(key.uppercased())
        } else {
            return nil
        }
        guard !modifiers.isEmpty else { return }
        for modifier in modifiers.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "+" }) {
            switch modifier.lowercased() {
            case "ctrl": control = true
            case "alt": alt = true
            case "shift": shift = true
            case "meta": meta = true
            default: return nil
            }
        }
    }
}

extension KeyChord: CustomStringConvertible {
    /// As input.conf writes it, modifiers in a fixed order: `Ctrl+Shift+LEFT`; `init(parsing:)` reads it back.
    public var description: String {
        var text = ""
        if control { text += "Ctrl+" }
        if alt { text += "Alt+" }
        if shift { text += "Shift+" }
        if meta { text += "Meta+" }
        return text + key
    }
}

/// A command line as in input.conf: a command name and its arguments, separated by spaces, e.g. `seek -5`; see
/// `words(in:)` for quotes and comments.
public struct InputCommand: Sendable, Equatable, CustomStringConvertible {
    public var name: String
    public var arguments: [String]

    public init(_ name: String, _ arguments: [String] = []) {
        self.name = name
        self.arguments = arguments
    }

    /// `nil` for a blank or comment line, or one `words(in:)` rejects.
    public init?(parsing text: String) {
        guard let words = Self.words(in: Substring(text)) else { return nil }
        self.init(words: words[...])
    }

    init?(words: ArraySlice<InputWord>) {
        guard let name = words.first else { return nil }
        self.init(name.text, words.dropFirst().map(\.text))
    }

    /// Words that `words(in:)` would split or read differently are written in double quotes, so the line reads back.
    public var description: String { ([name] + arguments).map(Self.quoted).joined(separator: " ") }

    /// The words of a command line with where each is in `text`, up to a word starting with `#`, which begins a comment
    /// (mpv; docs/architecture/player-api.md#key-bindings). A word in double quotes may hold spaces and `#`, and takes the
    /// escapes `\"`, `\\`, `\n`, `\r`, and `\t`; one in single quotes is read as written. `nil` if a quote is not closed, an
    /// escape is unknown, or a closing quote is followed by more than whitespace.
    public static func words(in text: Substring) -> [InputWord]? {
        var words: [InputWord] = []
        var index = text.startIndex
        while let start = text[index...].firstIndex(where: { !$0.isWhitespace }) {
            let word: String
            let end: String.Index
            switch text[start] {
            case "#":
                return words
            case "\"", "'":
                guard let quoted = unquoted(text, from: start) else { return nil }
                word = quoted.word
                end = quoted.end
                guard end == text.endIndex || text[end].isWhitespace else { return nil }
            default:
                // Unquoted, a backslash or quote inside a word is literal, as in mpv and input.conf files before quoting.
                end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
                word = String(text[start..<end])
            }
            words.append(InputWord(range: start..<end, text: word))
            index = end
        }
        return words
    }

    /// What a backslash and `character` stand for in a double-quoted word.
    private static func escaped(_ character: Character) -> Character? {
        switch character {
        case "\"", "\\": character
        case "n": "\n"
        case "r": "\r"
        case "t": "\t"
        default: nil
        }
    }

    /// The quoted word starting at `start` and the index after its closing quote.
    private static func unquoted(_ text: Substring, from start: String.Index) -> (word: String, end: String.Index)? {
        let quote = text[start]
        var word = ""
        var index = text.index(after: start)
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if character == quote { return (word, index) }
            if quote == "\"", character == "\\" {
                guard index < text.endIndex, let escaped = escaped(text[index]) else { return nil }
                word.append(escaped)
                index = text.index(after: index)
            } else {
                word.append(character)
            }
        }
        return nil
    }

    private static func quoted(_ word: String) -> String {
        let plain = !word.isEmpty && !["\"", "'", "#"].contains(word.first) && !word.contains(where: \.isWhitespace)
        guard !plain else { return word }
        var quoted = "\""
        for scalar in word.unicodeScalars {
            switch scalar {
            case "\"": quoted += "\\\""
            case "\\": quoted += "\\\\"
            case "\n": quoted += "\\n"
            case "\r": quoted += "\\r"
            case "\t": quoted += "\\t"
            default: quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "\""
    }

    /// Typed arguments if this is `command` with arguments its built-in descriptor accepts.
    public func arguments<Arguments>(of command: CommandKey<Arguments>) -> Arguments? {
        guard name == command.name, let descriptor = CommandDescriptor.builtins.first(where: { $0.name == name }) else { return nil }
        return descriptor.arguments(parsing: arguments) as? Arguments
    }

    /// The property a `set`, `add`, or `cycle` changes; `nil` for other commands.
    public var changedProperty: String? {
        arguments(of: .set)?.property ?? arguments(of: .add)?.property ?? arguments(of: .cycle)?.property
    }
}

/// A word of a command line: where it is in the line, and what it reads as, without quotes and escapes.
public struct InputWord: Sendable, Equatable {
    public let range: Range<String.Index>
    public let text: String
}

/// One input.conf line: `KEY command arguments…`.
public struct InputBinding: Sendable, Equatable {
    public var key: KeyChord
    public var command: InputCommand

    public init(_ key: KeyChord, _ command: InputCommand) {
        self.key = key
        self.command = command
    }

    /// `nil` unless the line has a valid key and a command. The key is the first word as written, never quoted, so keys
    /// such as `"` stay as they are; a line starting with `#` is a comment.
    public init?(parsing line: String) {
        let text = Substring(line)
        guard let start = text.firstIndex(where: { !$0.isWhitespace }), text[start] != "#" else { return nil }
        let end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
        guard let key = KeyChord(parsing: String(text[start..<end])), let words = InputCommand.words(in: text[end...]),
              let command = InputCommand(words: words[...]) else { return nil }
        self.init(key, command)
    }
}

/// Catalog entry of a command: its help text and how its arguments read from an `InputCommand`.
public struct CommandDescriptor: Sendable {
    public let name: String
    /// The name, then the arguments' syntax: `seek <seconds> [relative|absolute] [exact|keyframe]`.
    public let usage: String
    /// One English sentence for help and automation, e.g. `flow --list-commands` and MCP.
    public let summary: String
    private let parser: @Sendable ([String]) -> (any Sendable)?

    /// - Parameters:
    ///   - arguments: The syntax after the name: `<value>` required, `[...]` optional, `a|b` one of them.
    ///   - parse: Returns the arguments, or `nil` if the words are invalid.
    public init<Arguments>(
        _ key: CommandKey<Arguments>,
        arguments: String,
        summary: String,
        parse: @escaping @Sendable ([String]) -> Arguments?
    ) {
        name = key.name
        usage = arguments.isEmpty ? key.name : "\(key.name) \(arguments)"
        self.summary = summary
        parser = { words in parse(words).map { $0 as any Sendable } }
    }

    /// A command without arguments.
    public init(_ key: CommandKey<Void>, summary: String) {
        self.init(key, arguments: "", summary: summary) { $0.isEmpty ? () : nil }
    }

    /// The command's typed arguments as `any Sendable`, or `nil` if `words` are invalid.
    public func arguments(parsing words: [String]) -> (any Sendable)? {
        parser(words)
    }
}

extension CommandDescriptor {
    /// Built-in commands with a text form (docs/architecture/player-api.md#key-bindings).
    public static let builtins: [CommandDescriptor] = [
        CommandDescriptor(
            .seek,
            arguments: "<seconds> [relative|absolute] [exact|keyframe]",
            summary: "Seeks by the seconds, or to that time if absolute; exact unless keyframe."
        ) { words in
            guard let first = words.first, let seconds = Double(first), abs(seconds) < 9e9 else { return nil }
            var relative = true
            var mode = SeekMode.exact
            for flag in words.dropFirst() {
                switch flag {
                case "relative": relative = true
                case "absolute": relative = false
                case "exact": mode = .exact
                case "keyframe": mode = .keyframe
                default: return nil
                }
            }
            let time = MediaTime(seconds: seconds)
            return relative ? SeekRequest(by: time, mode: mode) : SeekRequest(to: time, mode: mode)
        },
        CommandDescriptor(
            .set,
            arguments: "<property> <value>",
            summary: "Sets a property: yes or no, a number, or text; no turns off an optional one such as sub.track."
        ) { words in
            words.count == 2 ? SetRequest(words[0], to: words[1]) : nil
        },
        CommandDescriptor(.add, arguments: "<property> [<amount>]", summary: "Adds the amount, 1 by default, to a numeric property.") { words in
            guard (1...2).contains(words.count), let amount = words.count == 2 ? Double(words[1]) : 1 else { return nil }
            return AddRequest(words[0], by: amount)
        },
        CommandDescriptor(
            .cycle,
            arguments: "<property> [up|down]",
            summary: "Toggles a Bool property or moves a property to its next value; down moves to the previous one."
        ) { words in
            guard (1...2).contains(words.count) else { return nil }
            switch words.count == 2 ? words[1] : "up" {
            case "up": return CycleRequest(words[0], .up)
            case "down": return CycleRequest(words[0], .down)
            default: return nil
            }
        },
        CommandDescriptor(.play, summary: "Resumes playback; restarts from the beginning after the end."),
        CommandDescriptor(.pause, summary: "Pauses playback."),
        CommandDescriptor(.stop, summary: "Unloads the media."),
        CommandDescriptor(.frameStep, arguments: "[<frames>]", summary: "Pauses and shows the next frame, or the previous one with -1.") { words in
            guard let word = words.first else { return .forward }
            guard words.count == 1, let frames = Int(word) else { return nil }
            return FrameStepRequest(frames: frames)
        },
    ]
}
