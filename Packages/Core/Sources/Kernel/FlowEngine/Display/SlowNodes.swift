import FlowDiagnostics
import FlowModuleAPI
import os

/// The Display Graph nodes bypassed for their GPU time, by identity and alike for the nodes of an instance. Slowness may
/// pass, as when macOS throttled the GPU, or not: a node runs again after a delay that doubles each time it is bypassed
/// again (docs/architecture/rendering.md#compilation). Seconds are of playing time, counted by the caller.
struct SlowNodes {
    /// Before the first retry.
    static let firstDelay = 30.0
    /// The delay grows to this, and starts over once the node ran this long. Until it does, a node bypassed again and
    /// again, soon or late, then changes the picture at most once in this time.
    static let longestDelay = 480.0
    /// A retry has this long before two timed frames far over the limit are enough to bypass it, until `spacing`.
    static let trial = 1.0
    /// From a retry that still runs to the next one, so each node is judged before the next one adds its load: longer than
    /// timing `DisplayPassTime.recentFrames` takes at one frame in 16.
    static let spacing = 10.0

    private struct State {
        /// Why plans leave the node out; `nil` while it runs again.
        var reason: String?
        var delay: Double
        /// Since it was bypassed or runs again.
        var time = 0.0
    }

    /// A node leaves once it ran well for `longestDelay`.
    private var states: [ObjectIdentifier: State] = [:]

    var isEmpty: Bool { states.isEmpty }

    /// Why plans leave `node` out; `nil` if they do not.
    func reason(_ node: ObjectIdentifier) -> String? {
        states[node]?.reason
    }

    /// `node` just runs again and had `trial` to show it is fast enough. Not for long: once it did, the first frames of a
    /// later pipeline, e.g. at another window size, say little.
    func isTried(_ node: ObjectIdentifier) -> Bool {
        states[node].map { $0.reason == nil && (Self.trial..<Self.spacing).contains($0.time) } ?? false
    }

    /// Leaves an instance's `nodes` out of plans, for longer if they ran again since they last were. Only the first time is
    /// an error: nodes too slow for this Mac fail every retry.
    mutating func bypass(_ nodes: [ObjectIdentifier], reason: String) {
        let earlier = nodes.first.flatMap { states[$0] }
        let delay = earlier.map { min($0.delay * 2, Self.longestDelay) } ?? Self.firstDelay
        let reason = "\(reason); runs again after \(Int(delay)) s of playback"
        FlowLog.graph.publish(earlier == nil ? .error : .info, "display node bypassed: \(reason)")
        for node in nodes { states[node] = State(reason: reason, delay: delay) }
    }

    /// `seconds` passed for `nodes`: returns the first one due to run again, unless another does since less than `spacing`.
    mutating func retry(_ nodes: [ObjectIdentifier], after seconds: Double) -> ObjectIdentifier? {
        var due: ObjectIdentifier?
        var isTrying = false
        for node in nodes {
            guard var state = states[node] else { continue }
            state.time += seconds
            if state.reason != nil {
                if due == nil, state.time >= state.delay { due = node }
            } else if state.time < Self.spacing {
                isTrying = true
            }
            states[node] = state.reason == nil && state.time >= Self.longestDelay ? nil : state
        }
        return isTrying ? nil : due
    }

    /// Plans have an instance's `nodes` again.
    mutating func run(_ nodes: [ObjectIdentifier]) {
        for node in nodes {
            states[node]?.reason = nil
            states[node]?.time = 0
        }
    }

    mutating func forget(_ nodes: [ObjectIdentifier]) {
        for node in nodes { states[node] = nil }
    }

    /// Forgets all but `nodes`.
    mutating func keep(_ nodes: Set<ObjectIdentifier>) {
        states = states.filter { nodes.contains($0.key) }
    }
}

extension SlowNodes {
    /// The passes in a plan of a module's node or an instance. An instance may spread its time over passes each within
    /// the limit; their minimums need not fall in the same frame, so their sum is a lower bound of its time in each of
    /// the latest frames.
    struct Timing {
        /// The instance's index in `render.display-nodes`; `nil` for a module's node.
        let entry: Int?
        /// The instance's `NodeType` id, named in the reason.
        let type: String?
        /// Its first node in the plan, named in the reason of a single pass.
        let first: any ShaderNode
        /// `SlowNodes.isTried`.
        let isTried: Bool
        private var passes = 0
        /// The sum of its passes' `DisplayPassTime.recentMinimum`.
        private var least: UInt64 = 0
        /// The sum of its passes' time per timed frame since the pipeline was made.
        private var mean: UInt64 = 0
        /// Timed frames since the pipeline was made, of the pass with the fewest: `least` counts only with a full window, so
        /// the sum covers every pass, and `mean` with more than the first, which may take longer than those after it.
        private var frames = UInt64.max

        init(entry: Int?, type: String?, first: any ShaderNode, isTried: Bool) {
            self.entry = entry
            self.type = type
            self.first = first
            self.isTried = isTried
        }

        mutating func add(_ pass: DisplayPassTime) {
            passes += 1
            least += pass.recentMinimum
            mean += pass.time / max(pass.frames, 1)
            frames = min(frames, pass.frames)
        }

        /// Why it is bypassed at `limit`, or `nil` if it is not.
        func slowReason(limit: UInt64) -> String? {
            let time: String
            if frames >= UInt64(DisplayPassTime.recentFrames), least > limit {
                time = "at least \(Self.milliseconds(least))"
            } else if isTried, frames > 1, mean > 2 * limit {
                time = "about \(Self.milliseconds(mean))"
            } else {
                return nil
            }
            let (name, over) = passes > 1 ? (type ?? first.descriptor.id, " over its \(passes) passes") : (first.descriptor.id, "")
            return "\(name) took \(time) of GPU time per frame\(over), over the \(Self.milliseconds(limit)) a frame shows"
        }

        /// `nanoseconds` in milliseconds to a tenth, e.g. `41.7 ms`.
        private static func milliseconds(_ nanoseconds: UInt64) -> String {
            let tenths = (nanoseconds + 50_000) / 100_000
            return "\(tenths / 10).\(tenths % 10) ms"
        }
    }
}
