import FlowPlayerAPI
import Foundation

extension KeyChord {
    /// The key as macOS menus write it: modifier symbols in the order ⌃⌥⇧⌘, then the key; a lowercase letter shows as
    /// its capital and an uppercase one adds ⇧, e.g. `m` is “M” and `Ctrl+M` is “⌃⇧M”.
    func label(locale: Locale = .current) -> String {
        var name = Self.symbols[key] ?? key
        var shift = shift
        if key == "SPACE" {
            name = String(localized: .flowUI("Space", locale: locale))
        } else if key.count == 1, let character = key.first, character.isLetter {
            shift = shift || character.isUppercase
            name = key.uppercased()
        }
        let modifiers = [(control, "⌃"), (alt, "⌥"), (shift, "⇧"), (meta, "⌘")]
        return modifiers.filter(\.0).map(\.1).joined() + name
    }

    private static let symbols = [
        "ENTER": "↩", "ESC": "⎋", "TAB": "⇥", "BS": "⌫", "DEL": "⌦", "LEFT": "←", "RIGHT": "→", "UP": "↑", "DOWN": "↓",
        "HOME": "↖", "END": "↘", "PGUP": "⇞", "PGDWN": "⇟",
    ]
}
