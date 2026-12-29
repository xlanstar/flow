/// Runs the commands that change a `MediaPipeline`'s parts (decoder fallbacks, format changes, subtitle track switches,
/// reselections) one at a time in request order (docs/architecture/engine.md#thread-model). Each halts a thread, swaps
/// what it uses, and starts it again, so two at once would each start the thread.
@MainActor
final class PipelineCommandQueue {
    private var last: Task<Void, Never>?
    /// Subtitle track switches requested so far.
    private var subtitleSwitches = 0

    nonisolated init() {}

    /// Runs `body` after the commands before it.
    func enqueue(_ body: @escaping @MainActor () async -> Void) {
        let previous = last
        last = Task {
            await previous?.value
            await body()
        }
    }

    /// Runs a subtitle track switch after the commands before it unless a later switch is requested first, since only
    /// the latest counts; `isCurrent` reports whether none was requested since.
    func enqueueSubtitleSwitch(_ body: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void) {
        subtitleSwitches += 1
        let mine = subtitleSwitches
        enqueue { [weak self] in
            guard let self, mine == subtitleSwitches else { return }
            await body { [weak self] in mine == self?.subtitleSwitches }
        }
    }
}
