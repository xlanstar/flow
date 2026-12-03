import Dispatch
import FlowModuleAPI
import Synchronization

/// A Frame Graph segment that runs its scripts' VapourSynth graph on its input. Each generation gets a graph of its own:
/// `reset` retires the current one and the next `next()` evaluates the scripts again. The graph `init` evaluated serves
/// the first generation, so a load evaluates the scripts once.
final class VapourSynthSegment: FrameSource {
    let spec: StreamSpec
    private let library: VapourSynthLibrary
    private let scripts: [VapourSynthScript]
    private let input: any FrameSource
    /// At most `maxHeldFrames` outputs alive at once.
    private let pool: PixelBufferPool
    private let current: Mutex<Current>

    private struct Current {
        var graph: VapourSynthGraph?
        /// `graph` served a `next()`; one that has not is still fresh, and `reset` keeps it.
        var pulled = false
        /// Bumped by `reset`, so a graph built for an earlier generation is not installed.
        var epoch = 0
    }

    /// Evaluates rebuilt graphs off the cooperative pool: evaluation blocks for as long as the script takes.
    private static let evaluation = DispatchQueue(label: "Flow.VapourSynth.Evaluation", qos: .userInitiated)

    /// Background, may block: evaluates the scripts once for the output's spec.
    init(library: VapourSynthLibrary, scripts: [VapourSynthScript], input: any FrameSource, maxHeldFrames: Int) throws(VapourSynthError) {
        precondition(maxHeldFrames > 0, "a segment holds at least one output")
        guard VapourSynthFormat.inputs.contains(input.spec.pixelFormat) else { throw .unsupportedInput("\(input.spec.pixelFormat)") }
        let graph = try VapourSynthGraph(library: library, scripts: scripts, input: input.spec)
        do {
            pool = try PixelBufferPool(graph.spec, allocationThreshold: maxHeldFrames)
        } catch {
            graph.retire()
            throw .call(error.description)
        }
        spec = graph.spec
        self.library = library
        self.scripts = scripts
        self.input = input
        current = Mutex(Current(graph: graph))
    }

    deinit {
        current.withLock { $0.graph }?.retire()
    }

    /// The current graph's input frames kept (`FrameExchange.State.window`).
    var inputWindow: Int? {
        current.withLock { $0.graph }?.exchange.state.withLock { $0.window }
    }

    /// The next output; `nil` at the end of the generation or when a `reset` overtakes the call.
    func next() async throws -> VideoFrame? {
        let (graph, epoch) = current.withLock { current in
            if current.graph != nil { current.pulled = true }
            return (current.graph, current.epoch)
        }
        if let graph { return try await graph.next(from: input, into: pool) }
        let built = try await rebuild()
        let installed = current.withLock { current in
            guard current.epoch == epoch, current.graph == nil else { return false }
            current.graph = built
            current.pulled = true
            return true
        }
        guard installed else {
            built.retire()
            return nil
        }
        return try await built.next(from: input, into: pool)
    }

    /// Retires the generation's graph unless no `next()` used it; does not reset the input, which `FlowGraph` resets
    /// itself.
    func reset() {
        current.withLock { current -> VapourSynthGraph? in
            current.epoch += 1
            guard current.pulled else { return nil }
            defer {
                current.graph = nil
                current.pulled = false
            }
            return current.graph
        }?.retire()
    }

    /// Returns at once when cancelled: the core bypasses a segment past its time limit by cancelling, and a seek waits
    /// for the cancelled call. The evaluation cannot be stopped; its graph is retired once it returns.
    private func rebuild() async throws -> VapourSynthGraph {
        let (library, scripts, input) = (library, scripts, input.spec)
        let pending = PendingEvaluation()
        let graph = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VapourSynthGraph, any Error>) in
                guard pending.wait(continuation) else { return }
                Self.evaluation.async {
                    // Cancelled while queued: quick seeks would otherwise queue an evaluation each.
                    guard !pending.isCancelled else { return }
                    pending.finish(Result { () throws(VapourSynthError) in
                        try VapourSynthGraph(library: library, scripts: scripts, input: input)
                    })
                }
            }
        } onCancel: {
            pending.cancel()
        }
        guard graph.spec == spec else {
            graph.retire()
            throw VapourSynthError.outputChanged
        }
        return graph
    }
}

/// A rebuild's evaluation and the call waiting for it, which cancellation ends first.
private final class PendingEvaluation: Sendable {
    private struct State {
        var waiter: CheckedContinuation<VapourSynthGraph, any Error>?
        var cancelled = false
    }

    private let state = Mutex(State())

    /// Keeps `waiter` for `finish`; `false` after resuming it, already cancelled.
    func wait(_ waiter: CheckedContinuation<VapourSynthGraph, any Error>) -> Bool {
        let cancelled = state.withLock { state in
            if !state.cancelled { state.waiter = waiter }
            return state.cancelled
        }
        if cancelled { waiter.resume(throwing: CancellationError()) }
        return !cancelled
    }

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            defer { state.waiter = nil }
            return state.waiter
        }?.resume(throwing: CancellationError())
    }

    /// Hands the result to the waiting call; retires the graph if none waits.
    func finish(_ result: Result<VapourSynthGraph, VapourSynthError>) {
        let waiter = state.withLock { state in
            defer { state.waiter = nil }
            return state.waiter
        }
        guard let waiter else {
            if case .success(let graph) = result { graph.retire() }
            return
        }
        waiter.resume(with: result.mapError { $0 })
    }
}
