import FlowMedia

// Key bindings as data (mpv input.conf): a key and a command line (docs/architecture/player-api.md#按鍵綁定).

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

/// A command line as in input.conf: a command name and its arguments, separated by spaces (no quoting), e.g. `seek -5`.
public struct InputCommand: Sendable, Equatable, CustomStringConvertible {
    public var name: String
    public var arguments: [String]

    public init(_ name: String, _ arguments: [String] = []) {
        self.name = name
        self.arguments = arguments
    }

    /// `nil` for a blank line.
    public init?(parsing text: String) {
        self.init(words: words(Substring(text)))
    }

    init?(words: ArraySlice<Substring>) {
        guard let name = words.first else { return nil }
        self.init(String(name), words.dropFirst().map(String.init))
    }

    public var description: String { ([name] + arguments).joined(separator: " ") }

    /// Typed arguments if this is `command` with arguments its built-in descriptor accepts.
    public func arguments<Arguments>(of command: CommandKey<Arguments>) -> Arguments? {
        guard name == command.name, let descriptor = CommandDescriptor.builtins.first(where: { $0.name == name }) else { return nil }
        return descriptor.arguments(parsing: arguments) as? Arguments
    }
}

/// One input.conf line: `KEY command arguments…`.
public struct InputBinding: Sendable, Equatable {
    public var key: KeyChord
    public var command: InputCommand

    public init(_ key: KeyChord, _ command: InputCommand) {
        self.key = key
        self.command = command
    }

    /// `nil` unless the line has a valid key and a command.
    public init?(parsing line: String) {
        self.init(words: words(Substring(line)))
    }

    private init?(words: ArraySlice<Substring>) {
        guard let first = words.first, let key = KeyChord(parsing: String(first)),
              let command = InputCommand(words: words.dropFirst()) else { return nil }
        self.init(key, command)
    }
}

private func words(_ text: Substring) -> ArraySlice<Substring> {
    text.split(whereSeparator: \.isWhitespace)[...]
}

/// Catalog entry of a command: how its arguments read from an `InputCommand`.
public struct CommandDescriptor: Sendable {
    public let name: String
    private let parser: @Sendable ([String]) -> (any Sendable)?

    /// - Parameter parse: Returns the arguments, or `nil` if the words are invalid.
    public init<Arguments>(_ key: CommandKey<Arguments>, parse: @escaping @Sendable ([String]) -> Arguments?) {
        name = key.name
        parser = { words in parse(words).map { $0 as any Sendable } }
    }

    /// A command without arguments.
    public init(_ key: CommandKey<Void>) {
        self.init(key) { $0.isEmpty ? () : nil }
    }

    /// The command's typed arguments as `any Sendable`, or `nil` if `words` are invalid.
    public func arguments(parsing words: [String]) -> (any Sendable)? {
        parser(words)
    }
}

extension CommandDescriptor {
    /// Built-in commands with a text form (docs/architecture/player-api.md#按鍵綁定).
    public static let builtins: [CommandDescriptor] = [
        // `seek <seconds> [relative|absolute] [exact|keyframe]`; relative and exact by default, as the arrow keys.
        CommandDescriptor(.seek) { words in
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
        // `add <property> [<amount>]`; 1 by default.
        CommandDescriptor(.add) { words in
            guard (1...2).contains(words.count), let amount = words.count == 2 ? Double(words[1]) : 1 else { return nil }
            return AddRequest(words[0], by: amount)
        },
        // `cycle <property> [up|down]`.
        CommandDescriptor(.cycle) { words in
            guard (1...2).contains(words.count) else { return nil }
            switch words.count == 2 ? words[1] : "up" {
            case "up": return CycleRequest(words[0], .up)
            case "down": return CycleRequest(words[0], .down)
            default: return nil
            }
        },
        CommandDescriptor(.play),
        CommandDescriptor(.pause),
        CommandDescriptor(.stop),
        // `frame-step [<frames>]`; 1 by default, -1 steps backward.
        CommandDescriptor(.frameStep) { words in
            guard let word = words.first else { return .forward }
            guard words.count == 1, let frames = Int(word) else { return nil }
            return FrameStepRequest(frames: frames)
        },
    ]
}
