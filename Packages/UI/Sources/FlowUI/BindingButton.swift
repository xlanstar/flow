import FlowPlayerAPI
import SwiftUI

/// Menu item for a key binding, with the key as its key equivalent.
struct BindingButton: View {
    let binding: InputBinding
    let model: PlayerModel?

    var body: some View {
        Button(binding.command.title(isPaused: model?.isPaused ?? true), action: perform)
            .keyboardShortcut(KeyboardShortcut(binding.key))
            .disabled(!(model?.canPerform(binding.command) ?? false))
    }

    private func perform() {
        model?.perform(binding.command)
    }
}
