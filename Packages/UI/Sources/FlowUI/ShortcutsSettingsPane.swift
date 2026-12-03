import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The Shortcuts pane (UI-07): the key bindings of `PlayerAPI.bindings` and the defaults input.conf removes, edited in
/// input.conf through `UserSettings` (docs/settings.md#inputconf).
struct ShortcutsSettingsPane: View {
    let model: SettingsModel
    @State private var editing: ShortcutEditing?

    var body: some View {
        Form {
            if !model.bindingsIssues.isEmpty {
                SettingsIssuesSection(issues: model.bindingsIssues)
            }
            Section {
                ForEach(Shortcut.list(bindings: model.player.bindings, defaults: model.settings.defaultBindings)) { shortcut in
                    ShortcutRow(model: model, shortcut: shortcut, editing: $editing)
                }
                Button {
                    editing = .add
                } label: {
                    Text("Add Shortcut…", bundle: #bundle)
                }
            } footer: {
                Text("A default key you remove is written as “ignore”.", bundle: #bundle)
                    .foregroundStyle(.secondary)
            }
            .disabled(!model.canEditBindings)
            SettingsFileSection(url: model.settings.bindingsURL, title: .flowUI("Key Bindings File"))
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { editing in
            ShortcutEditor(model: model, shortcut: editing.shortcut)
        }
    }
}

/// What the shortcut editor opens for.
enum ShortcutEditing: Identifiable {
    case add
    case edit(Shortcut)

    var id: String {
        switch self {
        case .add: ""
        case .edit(let shortcut): shortcut.key.description
        }
    }

    var shortcut: Shortcut? {
        if case .edit(let shortcut) = self { shortcut } else { nil }
    }
}
