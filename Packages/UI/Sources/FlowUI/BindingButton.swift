import FlowPlayerAPI
import SwiftUI

/// Menu item for a key binding, with the key as its key equivalent.
struct BindingButton: View {
    let binding: InputBinding
    let model: PlayerModel?

    var body: some View {
        let isEnabled = model?.canPerform(binding.command) ?? false
        Button(binding.command.title(isPaused: model?.isPaused ?? true), action: perform)
            // Disabled for want of media: none, since a disabled item still takes its key and ↑ ↓ or Return would not
            // reach the welcome window's list.
            .keyboardShortcut(model != nil && !isEnabled ? nil : KeyboardShortcut(binding.key))
            .disabled(!isEnabled)
    }

    private func perform() {
        model?.perform(binding.command)
    }
}
