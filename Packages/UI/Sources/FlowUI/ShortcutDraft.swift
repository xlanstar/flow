import FlowPlayerAPI
import Foundation

/// The shortcut editor's text: a key and a command line as input.conf writes them.
struct ShortcutDraft: Equatable {
    enum Command: Equatable {
        case valid(InputCommand)
        /// The name of no command in `PlayerAPI.commands`.
        case unknown(String)
        /// The command's arguments do not parse; its name and `CommandDescriptor.usage`.
        case invalidArguments(name: String, usage: String)
    }

    var key: String
    var command: String

    /// The key typed, if input.conf can hold it: a word starting with `#` begins a comment.
    var keyChord: KeyChord? {
        let text = key.trimmingCharacters(in: .whitespaces)
        return text.hasPrefix("#") ? nil : KeyChord(parsing: text)
    }

    /// `nil` while empty. `ignore` is valid: it removes a default binding.
    func checkCommand(in commands: [CommandDescriptor]) -> Command? {
        guard let command = InputCommand(parsing: command) else { return nil }
        if command == .ignore { return .valid(command) }
        guard let descriptor = commands.first(where: { $0.name == command.name }), !command.name.hasPrefix("#") else {
            return .unknown(command.name)
        }
        guard descriptor.arguments(parsing: command.arguments) != nil else { return .invalidArguments(name: command.name, usage: descriptor.usage) }
        return .valid(command)
    }
}
