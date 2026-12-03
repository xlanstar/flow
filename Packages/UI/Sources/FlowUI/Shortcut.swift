import FlowPlayerAPI
import Foundation

/// A row of the Shortcuts page: a key's binding and how input.conf changed it.
struct Shortcut: Identifiable, Equatable {
    enum Origin: Equatable {
        /// As the defaults bind it.
        case standard
        /// input.conf replaces the default command.
        case changed
        /// input.conf binds a key the defaults do not.
        case added
        /// input.conf removes the default (`KEY ignore`).
        case removed
    }

    let key: KeyChord
    /// What the key runs; the default for a removed one.
    let command: InputCommand
    let origin: Origin

    var id: KeyChord { key }

    /// The menu title of the command; play and pause as one.
    var title: LocalizedStringResource {
        if command.arguments(of: .cycle)?.property == PropertyKey<Bool>.playbackPaused.name {
            return .flowUI("Play or Pause")
        }
        return command.title(isPaused: true)
    }

    /// The defaults in their order, each as input.conf leaves it, then the keys input.conf adds in the order
    /// `PlayerAPI.bindings` lists them.
    static func list(bindings: [InputBinding], defaults: [InputBinding]) -> [Self] {
        var shortcuts: [Self] = []
        for binding in defaults {
            if let current = bindings.first(where: { $0.key == binding.key }) {
                let origin: Origin = current.command == binding.command ? .standard : .changed
                shortcuts.append(Shortcut(key: binding.key, command: current.command, origin: origin))
            } else {
                shortcuts.append(Shortcut(key: binding.key, command: binding.command, origin: .removed))
            }
        }
        for binding in bindings where !defaults.contains(where: { $0.key == binding.key }) {
            shortcuts.append(Shortcut(key: binding.key, command: binding.command, origin: .added))
        }
        return shortcuts
    }
}

extension InputCommand {
    /// input.conf's `KEY ignore`: removes the key's default binding.
    static let ignore = InputCommand("ignore")
}
