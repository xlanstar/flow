import FlowMedia
import FlowPlayerAPI

/// What runs on the current video, from a read of `PlayerAPI.statistics`: the Processing page's Pipeline section and
/// what the rows of the node lists show (docs/settings.md#settings-window). Equatable, so an unchanged read redraws nothing.
struct ProcessingPipeline: Equatable {
    /// A Frame Graph segment.
    struct Segment: Equatable {
        var runtime: String
        /// `NodeDescriptor.id` of its nodes.
        var nodes: [String]
        /// Mean since it started; `nil` before its first frame or once bypassed.
        var timePerFrame: Duration?
        /// Frames per second it outputs, if it changes the rate of what it reads.
        var retimedFrameRate: Double?
        /// Why the player bypassed it (English).
        var bypassReason: String?
    }

    /// An entry of `render.frame-nodes` left out before it ran.
    struct SkippedEntry: Equatable {
        /// Index in `render.frame-nodes`.
        var entry: Int
        /// Its node's id, or its type.
        var id: String
        /// English.
        var reason: String
        /// The user turned it off: not a problem.
        var isUserBypass = false
    }

    /// A node offered to the Display Graph.
    struct DisplayNode: Equatable {
        var id: String
        /// Index of the pass it runs in; `nil` if left out.
        var pass: Int?
        /// English; `nil` if it runs.
        var skippedReason: String?
        /// Left out, as is every node of its entry, which is on: a node left out beside others that run is a step this
        /// video does not need, and a module's own, e.g. a scaler `render.scale` did not pick.
        var isProblem = false
        /// Mean GPU time of its pass over the frames measured since the plan was built; `nil` before one.
        var gpuTimePerFrame: Duration?
        /// Its pass also runs built-in steps, which `gpuTimePerFrame` includes.
        var sharesPass = false
        /// Why the player bypassed it while playing (English).
        var bypassReason: String?
    }

    /// A Display Graph hook and its nodes, in the order they run.
    struct HookNodes: Equatable {
        /// `Hook.description`, e.g. `main`.
        var hook: String
        var nodes: [DisplayNode]
    }

    /// `false` without a video track.
    var hasVideo = false
    var segments: [Segment] = []
    var skippedEntries: [SkippedEntry] = []
    var hooks: [HookNodes] = []
    /// Passes in the Display Graph plan.
    var passCount = 0
    /// By entry of `render.frame-nodes` and `render.display-nodes`, for `NodeListEditor.statistics`.
    var frameEntries: [Int: NodeEntryStatistics] = [:]
    var displayEntries: [Int: NodeEntryStatistics] = [:]

    init() {}

    init(_ statistics: PlayerStatistics) {
        hasVideo = statistics.video != nil
        passCount = statistics.planPassCount
        var rate = statistics.video?.source.frameRate
        for segment in statistics.frameSegments {
            var row = Segment(runtime: segment.runtime, nodes: segment.nodes, bypassReason: segment.bypassReason)
            if segment.bypassReason == nil {
                if segment.outputFrames > 0 { row.timePerFrame = .nanoseconds(segment.time / segment.outputFrames) }
                if let output = segment.frameRate, output != rate { row.retimedFrameRate = output.perSecond }
                // A bypassed segment's output reaches nothing: the next reads what it read.
                rate = segment.frameRate
            }
            segments.append(row)
        }
        let running = statistics.runningDisplayEntries
        for node in statistics.nodes {
            switch node.position {
            case .frame(let entry):
                addFrameNode(node, of: entry)
            case .display(let hook?, let entry):
                if let entry { displayEntries[entry, default: NodeEntryStatistics(type: node.type)].add(node, at: hook) }
                addDisplayNode(node, at: hook, isProblem: node.isLeftOut && entry.map(running.contains) == false)
            case .display(nil, let entry?):
                displayEntries[entry, default: NodeEntryStatistics(type: node.type)].add(node, at: nil)
            case .display(nil, nil):
                break
            }
        }
    }

    private mutating func addFrameNode(_ node: PlayerStatistics.NodeStatus, of entry: Int) {
        var statistics = frameEntries[entry] ?? NodeEntryStatistics(type: node.type)
        if let index = node.segment, segments.indices.contains(index) {
            let segment = segments[index]
            statistics.isRunning = segment.bypassReason == nil
            statistics.timePerFrame = segment.timePerFrame
            statistics.retimedFrameRate = segment.retimedFrameRate
            statistics.bypassReason = segment.bypassReason
        } else if let reason = node.skippedReason {
            statistics.add(node, at: nil)
            skippedEntries.append(SkippedEntry(entry: entry, id: node.id, reason: reason, isUserBypass: node.isTurnedOff))
        }
        frameEntries[entry] = statistics
    }

    private mutating func addDisplayNode(_ node: PlayerStatistics.NodeStatus, at hook: String, isProblem: Bool) {
        let display = DisplayNode(
            id: node.id,
            pass: node.pass,
            skippedReason: node.skippedReason,
            isProblem: isProblem,
            gpuTimePerFrame: node.gpuTimePerFrame,
            sharesPass: node.sharesPass,
            bypassReason: node.bypassReason
        )
        if hooks.last?.hook == hook {
            hooks[hooks.count - 1].nodes.append(display)
        } else {
            hooks.append(HookNodes(hook: hook, nodes: [display]))
        }
    }
}

extension NodeEntryStatistics {
    /// Adds a node of the entry, offered at `hook`, or left out before it made nodes (`nil`).
    fileprivate mutating func add(_ node: PlayerStatistics.NodeStatus, at hook: String?) {
        if let hook, !hooks.contains(hook) { hooks.append(hook) }
        if node.changesPicture { isRunning = true }
        if node.isLeftOut, let reason = node.skippedReason, !skipReasons.contains(reason) { skipReasons.append(reason) }
        if let time = node.gpuTimePerFrame { gpuTimePerFrame = (gpuTimePerFrame ?? .zero) + time }
        if let reason = node.bypassReason { bypassReason = reason }
    }
}
