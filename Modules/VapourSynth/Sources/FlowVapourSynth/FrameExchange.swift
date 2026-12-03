import CVapourSynth
import Dispatch
import FlowMedia
import Synchronization

/// What VapourSynth's threads and a segment's `next()` share for one graph: the input frames the source filter
/// (`video_in`) hands out, the output frames requested, and the wakeups both ways.
///
/// VapourSynth asks for frames by number; the segment pulls its input in order. So input `n` is the `n`th frame of the
/// generation, kept in a window of the latest frames: the source filter waits while `next()` pulls up to a frame ahead,
/// and fails a frame older than the window. The window grows with how far the script's requests reach (`State.window`).
// @unchecked Sendable: the mutable state is behind `state`; VSFrames are reference counted by VapourSynth, safe to pass
// between threads.
final class FrameExchange: @unchecked Sendable {
    /// The most input frames kept for requests that come back to them, as temporal filters do:
    /// `SegmentRequirements.heldInputFrames`.
    static let maxInputWindow = 16

    /// Timing and description of an input frame.
    struct Input {
        var pts: MediaTime
        var duration: MediaTime
        var geometry: FrameGeometry
        var generation: UInt32
    }

    struct State {
        /// The script is being evaluated, before the graph has a `next()` to feed the source filter.
        var evaluating = true
        var retired = false
        /// VSFrames of the inputs in the window, by input number.
        var frames: [Int: Frame] = [:]
        /// Inputs kept behind the latest. Each costs a frame of memory (25 MB at 4K 10-bit), so it starts at the
        /// outputs requested ahead, all a script reading each input once needs, and grows with the requests up to
        /// `maxInputWindow`; never shrinks, so an input once dropped stays dropped. Retimed graphs keep the most:
        /// their input numbers do not follow the outputs'.
        var window = VapourSynthGraph.lookahead
        /// Without retiming input `n` is output `n`'s, so inputs pulled past the outputs requested show a script
        /// reading ahead.
        var tracksAhead = true
        /// Inputs in the window the source filter has handed out, so another request for one comes back to it.
        var served: Set<Int> = []
        /// Inputs from the output position on, for the outputs' timing without retiming.
        var inputs: [Int: Input] = [:]
        var first: Input?
        var last: Input?
        /// Inputs pulled so far.
        var received = 0
        /// Inputs in the generation, once the input ended.
        var inputEnd: Int?
        /// Why pulling the input failed.
        var inputFailure: String?
        /// The input the source filter waits for.
        var demand: Int?
        /// Outputs requested and finished, not yet taken.
        var outputs: [Int: Result<Frame, VapourSynthError>] = [:]
        /// The next output `next()` returns.
        var position = 0
        /// Outputs requested so far, from 0.
        var requested = 0
        /// Bumped by every change of VapourSynth's threads, so `next()` waits only when nothing changed since it looked.
        var version = 0
        var waiter: CheckedContinuation<Void, Never>?

        mutating func grow(to frames: Int) {
            window = min(max(window, frames), FrameExchange.maxInputWindow)
        }
    }

    /// A `VSFrame` reference.
    // @unchecked Sendable: VapourSynth frames are reference counted and not written once made, so any thread may use
    // or free them.
    struct Frame: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    let state = Mutex(State())
    /// Wakes the source filter when its input arrives or the graph retires. VapourSynth calls the source filter one
    /// frame at a time (`fmUnordered`), so one semaphore serves it.
    private let sourceWakeup = DispatchSemaphore(value: 0)
    /// Output requests and `next()` calls in progress; the graph is freed once none is.
    let activity = DispatchGroup()
    private let api: UnsafePointer<VSAPI>

    init(api: UnsafePointer<VSAPI>) {
        self.api = api
    }

    /// The scripts evaluated: the source filter hands out frames from now on.
    func finishEvaluation(isRetimed: Bool) {
        state.withLock { state in
            state.evaluating = false
            guard isRetimed else { return }
            state.window = Self.maxInputWindow
            state.tracksAhead = false
        }
    }

    // MARK: VapourSynth's threads

    /// The source filter's `getFrame`: input `n` with a new reference, waiting for `next()` to pull it.
    func input(_ n: Int) -> Result<OpaquePointer, SourceFailure> {
        while true {
            let (step, waiter) = state.withLock { state -> (SourceStep, CheckedContinuation<Void, Never>?) in
                if state.retired { return (.fail("the segment was reset"), nil) }
                if state.evaluating { return (.fail("video_in has no frames while the script is evaluated"), nil) }
                if let frame = state.frames[n] {
                    if !state.served.insert(n).inserted {
                        // A request coming back reaches this far behind the latest; one reaching a little further may
                        // follow, from the outputs requested ahead.
                        state.grow(to: state.received - n + VapourSynthGraph.lookahead)
                    }
                    return (.frame(frame), nil)
                }
                // Past the end: the last frame, as the boundary.
                if let end = state.inputEnd, n >= end, let frame = state.frames[end - 1] { return (.frame(frame), nil) }
                if let failure = state.inputFailure { return (.fail(failure), nil) }
                if n < state.received { return (.fail("input \(n) left the window of \(state.window) frames"), nil) }
                state.demand = n
                state.version += 1
                defer { state.waiter = nil }
                return (.wait, state.waiter)
            }
            waiter?.resume()
            switch step {
            case .frame(let frame):
                guard let reference = api.pointee.addFrameRef(frame.pointer) else { return .failure(SourceFailure(message: "no frame")) }
                return .success(reference)
            case .fail(let message): return .failure(SourceFailure(message: message))
            case .wait: sourceWakeup.wait()
            }
        }
    }

    struct SourceFailure: Error {
        let message: String
    }

    private enum SourceStep {
        case frame(Frame)
        case fail(String)
        case wait
    }

    /// `getFrameAsync`'s callback for output `n`; takes the frame's reference.
    func finish(_ n: Int, frame: OpaquePointer?, error: String?) {
        let waiter = state.withLock { state in
            state.outputs[n] = frame.map { .success(Frame(pointer: $0)) } ?? .failure(.frame(n, error ?? "no frame"))
            return wake(&state)
        }
        waiter?.resume()
        activity.leave()
    }

    // MARK: The segment

    /// Adds the next input, dropping the one leaving the window; frees `frame` instead once retired. `keepsTiming`
    /// records `input` for the output of the same number.
    func add(_ frame: Frame, _ input: Input, keepsTiming: Bool) {
        let evicted = state.withLock { state -> Frame? in
            guard !state.retired else { return frame }
            let index = state.received
            state.frames[index] = frame
            if keepsTiming { state.inputs[index] = input }
            if state.first == nil { state.first = input }
            state.last = input
            state.received += 1
            if state.tracksAhead {
                // A script reading `ahead` past its output reads as far behind it too, as temporal filters do.
                let ahead = state.received - max(state.requested, state.position + 1)
                state.grow(to: VapourSynthGraph.lookahead + 2 * ahead)
            }
            let evicted = index - state.window
            state.served.remove(evicted)
            return state.frames.removeValue(forKey: evicted)
        }
        if let evicted { api.pointee.freeFrame(evicted.pointer) }
    }

    /// The input ended after `received` frames.
    func endInput() {
        state.withLock { $0.inputEnd = $0.received }
    }

    /// The input failed; requests waiting for it fail too.
    func failInput(_ error: any Error) {
        state.withLock { $0.inputFailure = "the input failed: \(error)" }
        wakeSource()
    }

    /// Lets the source filter look again once its demand is met.
    func wakeSource() {
        let waiting = state.withLock { state in
            guard let demand = state.demand,
                  state.retired || state.inputFailure != nil || demand < state.received || state.inputEnd != nil else { return false }
            state.demand = nil
            return true
        }
        if waiting { sourceWakeup.signal() }
    }

    /// Fails everything waiting, so outstanding requests finish and the graph can be freed.
    func retire() {
        let (waiter, sourceWaits) = state.withLock { state in
            state.retired = true
            defer { state.demand = nil }
            return (wake(&state), state.demand != nil)
        }
        waiter?.resume()
        if sourceWaits { sourceWakeup.signal() }
    }

    /// Waits until VapourSynth's threads change something after `version`, or the task is cancelled.
    func wait(after version: Int) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state in
                    if state.version != version || Task.isCancelled { return true }
                    state.waiter = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            state.withLock { state in
                defer { state.waiter = nil }
                return state.waiter
            }?.resume()
        }
    }

    /// Releases the frames still held; after the last request and `next()`.
    func releaseFrames() {
        let frames = state.withLock { state in
            defer {
                state.frames = [:]
                state.outputs = [:]
            }
            return Array(state.frames.values) + state.outputs.values.compactMap { try? $0.get() }
        }
        for frame in frames {
            api.pointee.freeFrame(frame.pointer)
        }
    }

    private func wake(_ state: inout State) -> CheckedContinuation<Void, Never>? {
        state.version += 1
        defer { state.waiter = nil }
        return state.waiter
    }
}
