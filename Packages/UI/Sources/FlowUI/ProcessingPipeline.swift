import FlowMedia
import FlowPlayerAPI

/// What runs on the current video, from a read of `PlayerAPI.statistics`: the Processing page's Pipeline section and
/// what the Preprocessing rows show (docs/settings.md#設定視窗). Equatable, so an unchanged read redraws nothing.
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
        /// The user bypassed it: not a problem.
        var isUserBypass = false
    }

    /// A node offered to the Display Graph.
    struct DisplayNode: Equatable {
        var id: String
        /// Index of the pass it runs in; `nil` if left out.
        var pass: Int?
        /// English; `nil` if it runs.
        var skippedReason: String?
        /// A user shader's, not a module's.
        var isUserShader: Bool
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
    /// By entry of `render.frame-nodes`, for `FrameNodeEditor.statistics`.
    var frameNodes: [FrameNodeStatistics] = []
    /// By name in `render.user-shaders`, for `UserShaderEditor.statistics`.
    var userShaders: [String: UserShaderStatistics] = [:]

    init() {}

    /// `isBypassed`: whether the user bypassed entry `i` of `render.frame-nodes`.
    init(_ statistics: PlayerStatistics, isBypassed: (Int) -> Bool = { _ in false }) {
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
        for node in statistics.nodes {
            switch node.position {
            case .frame(let entry):
                if entry >= frameNodes.count { frameNodes += Array(repeating: FrameNodeStatistics(), count: entry + 1 - frameNodes.count) }
                if let index = node.segment, segments.indices.contains(index) {
                    let segment = segments[index]
                    frameNodes[entry].timePerFrame = segment.timePerFrame
                    frameNodes[entry].retimedFrameRate = segment.retimedFrameRate
                    frameNodes[entry].bypassReason = segment.bypassReason
                } else if let reason = node.skippedReason {
                    frameNodes[entry].skipReason = reason
                    skippedEntries.append(SkippedEntry(entry: entry, id: node.id, reason: reason, isUserBypass: isBypassed(entry)))
                }
            case .display(let hook?, _):
                addDisplayNode(node, at: hook)
            case .display(nil, _):
                break
            }
        }
    }

    private mutating func addDisplayNode(_ node: PlayerStatistics.NodeStatus, at hook: String) {
        let time: Duration? = node.gpuFrames > 0 ? .nanoseconds(node.gpuTime / node.gpuFrames) : nil
        // By name, not entry: the list may have changed since the plan was built.
        if let name = node.userShader {
            var shader = userShaders[name] ?? UserShaderStatistics()
            if let reason = node.skippedReason {
                let skip = UserShaderStatistics.SkippedHook(hook: hook, reason: reason)
                if !shader.skippedHooks.contains(skip) { shader.skippedHooks.append(skip) }
            }
            if let time { shader.gpuTimePerFrame = (shader.gpuTimePerFrame ?? .zero) + time }
            if let reason = node.bypassReason { shader.bypassReason = reason }
            userShaders[name] = shader
        }
        let display = DisplayNode(
            id: node.id,
            pass: node.pass,
            skippedReason: node.skippedReason,
            isUserShader: node.userShader != nil,
            gpuTimePerFrame: time,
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
