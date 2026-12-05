public import FlowPlayerAPI

// Key bindings (`PlayerAPI.bindings`) run their command lines through the player.
extension PlayerModel {
    /// Window commands always; the rest only with media, like the Playback menu, and seeks only in seekable media.
    public func canPerform(_ command: InputCommand) -> Bool {
        command.isWindowCommand || hasMedia && (isSeekable || !command.changesPosition)
    }

    /// Runs a key binding's command.
    public func perform(_ command: InputCommand) {
        guard canPerform(command) else { return }
        Task { await execute(command) }
        // Visual feedback: the control bar shows the new state, position, volume, or speed.
        if !command.isWindowCommand { noteActivity() }
    }

    public func toggleFullScreen() {
        Task { await execute(.cycle, CycleRequest(.windowFullScreen)) }
    }
}
