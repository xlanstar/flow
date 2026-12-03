import FlowPlayerAPI
import SwiftUI

/// A key, what it runs and how input.conf changed it, and a menu to edit, remove, or restore it.
struct ShortcutRow: View {
    let model: SettingsModel
    let shortcut: Shortcut
    @Binding var editing: ShortcutEditing?

    var body: some View {
        LabeledContent {
            HStack {
                Text(shortcut.key.label())
                    .foregroundStyle(shortcut.origin == .removed ? .secondary : .primary)
                Menu {
                    actions
                } label: {
                    Label {
                        Text("Actions for \(Text(shortcut.title))", bundle: #bundle)
                    } icon: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
            }
        } label: {
            Text(shortcut.title)
                .foregroundStyle(shortcut.origin == .removed ? .secondary : .primary)
            detail
        }
    }

    @ViewBuilder private var actions: some View {
        if shortcut.origin != .removed {
            Button {
                editing = .edit(shortcut)
            } label: {
                Text("Edit…", bundle: #bundle)
            }
        }
        switch shortcut.origin {
        case .standard:
            remove
        case .changed:
            restore
            remove
        case .added:
            remove
        case .removed:
            restore
        }
    }

    private var remove: some View {
        Button(role: .destructive) {
            model.remove(shortcut)
        } label: {
            Text("Remove", bundle: #bundle)
        }
    }

    private var restore: some View {
        Button {
            model.resetBinding(shortcut.key)
        } label: {
            Text("Restore Default", bundle: #bundle)
        }
    }

    /// The command line, never translated, and whether input.conf changed it.
    private var detail: Text {
        let command = shortcut.command.description
        return switch shortcut.origin {
        case .standard: Text(verbatim: command)
        case .changed: Text("Changed: \(command)", bundle: #bundle)
        case .added: Text("Added: \(command)", bundle: #bundle)
        case .removed: Text("Removed: \(command)", bundle: #bundle)
        }
    }
}
