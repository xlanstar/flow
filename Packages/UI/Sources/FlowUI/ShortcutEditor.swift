import FlowPlayerAPI
import SwiftUI

/// Adds a key binding, or changes the command of one, as input.conf writes them: a key such as `Meta+r` and a command
/// line such as `cycle video.rotate`.
struct ShortcutEditor: View {
    let model: SettingsModel
    /// The key being edited; `nil` to add one.
    private let key: KeyChord?
    @State private var draft: ShortcutDraft
    @Environment(\.dismiss) private var dismiss

    init(model: SettingsModel, shortcut: Shortcut?) {
        self.model = model
        key = shortcut?.key
        let command = shortcut.map { $0.origin == .removed ? "" : $0.command.description } ?? ""
        _draft = State(initialValue: ShortcutDraft(key: shortcut?.key.description ?? "", command: command))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let key {
                        LabeledContent {
                            Text(key.label())
                        } label: {
                            Text("Key", bundle: #bundle)
                        }
                    } else {
                        TextField(text: $draft.key, prompt: Text(verbatim: "Meta+r")) {
                            Text("Key", bundle: #bundle)
                        }
                        keyStatus
                    }
                    TextField(text: $draft.command, prompt: Text(verbatim: "cycle video.rotate")) {
                        Text("Command", bundle: #bundle)
                    }
                    commandStatus
                } header: {
                    key == nil ? Text("Add Shortcut", bundle: #bundle) : Text("Edit Shortcut", bundle: #bundle)
                } footer: {
                    Text("Commands: \(commandNames)", bundle: #bundle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: save) {
                    Text("Save", bundle: #bundle)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(binding == nil)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: PlayerDesign.shortcutEditorWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// What Save writes, once both fields are valid.
    private var binding: InputBinding? {
        guard let chord = key ?? draft.keyChord, case .valid(let command) = draft.checkCommand(in: model.player.commands) else { return nil }
        return InputBinding(chord, command)
    }

    @ViewBuilder private var keyStatus: some View {
        if !draft.key.trimmingCharacters(in: .whitespaces).isEmpty {
            if let chord = draft.keyChord {
                if let current = model.player.bindings.first(where: { $0.key == chord }) {
                    Text("\(chord.label()) replaces “\(Text(Shortcut(key: chord, command: current.command, origin: .standard).title))”.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: chord.label())
                        .foregroundStyle(.secondary)
                }
            } else {
                problem(Text("Not a key: write modifiers such as Meta+ before a key such as r or SPACE.", bundle: #bundle))
            }
        }
    }

    @ViewBuilder private var commandStatus: some View {
        switch draft.checkCommand(in: model.player.commands) {
        case .unknown(let name): problem(Text("“\(name)” isn’t a command.", bundle: #bundle))
        case .invalidArguments(let name, let usage):
            problem(Text("The arguments don’t fit “\(name)”.", bundle: #bundle))
            // input.conf syntax, so not translated.
            Text(verbatim: usage)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .valid, nil: EmptyView()
        }
    }

    private func problem(_ text: Text) -> some View {
        Label {
            text
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
        }
    }

    /// Not translated, as in input.conf.
    private var commandNames: String {
        (model.player.commands.map(\.name) + [InputCommand.ignore.name]).joined(separator: ", ")
    }

    private func save() {
        guard let binding else { return }
        model.bind(binding.key, to: binding.command)
        dismiss()
    }
}
