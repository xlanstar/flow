import FlowModuleAPI
import Synchronization

/// Cancels the media sources, openers, and demuxers of one load or thumbnail worker, also ones still being opened: added
/// after `cancel()`, they are cancelled at once (docs/architecture/engine.md#interruption).
final class MediaCancellation: Sendable {
    /// Only `cancel()` is called through it, which `MediaSource`, `MediaOpener`, and `Demuxer` allow from any thread.
    private struct Target: @unchecked Sendable {
        var source: (any MediaSource)?
        var opener: (any MediaOpener)?
        var demuxer: (any Demuxer)?

        func cancel() {
            source?.cancel()
            opener?.cancel()
            demuxer?.cancel()
        }
    }

    private let state = Mutex<(cancelled: Bool, targets: [Target])>((false, []))

    var isCancelled: Bool { state.withLock(\.cancelled) }

    /// Any thread.
    func add(_ source: any MediaSource) {
        add(Target(source: source))
    }

    /// Any thread: the opener a demuxer gets, so its opens while the demuxer is made are cancelled too.
    func add(_ opener: any MediaOpener) {
        add(Target(opener: opener))
    }

    /// Any thread.
    func add(_ demuxer: any Demuxer) {
        add(Target(demuxer: demuxer))
    }

    /// Any thread; at most once per target.
    func cancel() {
        let targets = state.withLock { state -> [Target] in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            defer { state.targets = [] }
            return state.targets
        }
        // Each demuxer before the source it was made from, as `PacketSource.cancel()`.
        for target in targets.reversed() { target.cancel() }
    }

    /// Any thread: forgets the targets without cancelling them, once something else owns stopping them (a pipeline's
    /// Demux thread), so they are not kept alive here.
    func disarm() {
        state.withLock { $0.targets = [] }
    }

    private func add(_ target: Target) {
        let cancelled = state.withLock { state in
            if !state.cancelled { state.targets.append(target) }
            return state.cancelled
        }
        if cancelled { target.cancel() }
    }
}
