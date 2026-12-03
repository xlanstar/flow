import FlowController
import FlowPlayerAPI

extension InputConfDocument {
    /// The text with `key` bound to `command` and everything else kept, comments included: replaces the command of the
    /// key's last line, where the binding applies, else adds a line at the end.
    func binding(_ key: KeyChord, to command: InputCommand) -> String {
        var text = text
        if let line = lines.last(where: { $0.binding?.key == key }), let range = line.command {
            text.replaceSubrange(range, with: command.description)
        } else {
            if !text.isEmpty, text.last?.isNewline == false { text += "\n" }
            text += "\(key) \(command)\n"
        }
        return text
    }

    /// The text without the lines that bind `key`.
    func removingBindings(of key: KeyChord) -> String {
        var text = ""
        for line in lines where line.binding?.key != key {
            text += self.text[line.range]
        }
        return text
    }
}
