import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import os

/// The user's properties the Display Graph depends on.
struct DisplayOptions: Equatable {
    var render = RenderOptions()
    /// The properties modules' nodes read (`NodeDescriptor.properties`) that are registered.
    var nodeProperties: [String: PropertyValue] = [:]
}

@MainActor
extension DisplayOptions {
    /// The current values of `player`'s properties, with those `nodes` read.
    init(_ player: any PlayerAPI, nodes: [DisplayNodes.Node] = []) {
        render = RenderOptions(player)
        for name in DisplayNodes.propertyNames(of: nodes.map(\.node)) {
            nodeProperties[name] = player.value(ofProperty: name)
        }
    }
}

@MainActor
extension RenderOptions {
    /// The current values of `player`'s properties.
    init(_ player: any PlayerAPI) {
        self.init(
            rotation: Rotation(degrees: player.value(of: .videoRotate)) ?? .none,
            adjustment: UserColorAdjustment(
                brightness: player.value(of: .videoBrightness),
                contrast: player.value(of: .videoContrast),
                saturation: player.value(of: .videoSaturation),
                gamma: player.value(of: .videoGamma)
            ),
            scaler: ScalerChoice(player.value(of: .renderScale)),
            scaleLight: player.value(of: .renderScaleLight),
            toneMapper: ToneMapChoice(player.value(of: .renderToneMap)),
            dither: DitherChoice(player.value(of: .renderDither))
        )
    }
}

/// Compiles one media's Display Graph and has the connection make a pipeline for it, trying candidate plans in order
/// (docs/architecture/rendering.md#編譯): with overlays, then, until a pipeline exists, without them; each with
/// modules' nodes, then without them if the runtime rejects the plan with them. Keeps the current plan, so an unchanged
/// plan makes no pipeline. A candidate the runtime has not prepared makes none either: the caller prepares it off the
/// main actor and compiles again. Control plane.
@MainActor
final class DisplayCompiler {
    /// A pipeline for a new plan.
    struct PlannedPipeline {
        let compiled: DisplayGraph.Compiled
        let pipeline: any DisplayPipeline

        var plan: DisplayPlan { compiled.plan }
    }

    /// What `compile` did.
    enum Compilation {
        /// Nothing to build: the target has no size, or the plan is the current one.
        case unchanged
        case built(PlannedPipeline)
        /// The runtime must prepare this candidate first (`DisplayRuntime.preparePipeline`); nothing was made and the
        /// current plan stays. Compile again after `didPrepare`.
        case needsPreparation(DisplayGraph.Compiled)
    }

    /// The frames plans are compiled for.
    private(set) var source: StreamSpec
    var options = DisplayOptions() {
        // A bypassed node reading a value that changed may run in time now.
        didSet {
            let (new, old) = (options.nodeProperties, oldValue.nodeProperties)
            guard new != old, !bypassed.isEmpty else { return }
            let changed = Set(new.keys).union(old.keys).filter { new[$0] != old[$0] }
            retry(nodes.filter { $0.node.descriptor.properties.contains(where: changed.contains) })
        }
    }
    /// The nodes offered, as when the media loaded or last `setNodes`.
    private(set) var nodes: [DisplayNodes.Node]
    let runtime: any DisplayRuntime
    /// `runtime.supportedSteps`, which plans stay within.
    private let supportedSteps: SupportedSteps
    /// Current plan; `nil` until the target has a size.
    private(set) var plan: DisplayPlan?
    /// What tone maps the current plan's HDR (`DisplayGraph.Compiled.toneMapper`).
    private(set) var toneMapper: String?
    /// Offered nodes the current plan leaves out and why, e.g. one at a hook the picture never reaches; for statistics.
    private(set) var skippedNodes: [SkippedNode] = []
    /// `nodes` when the current plan was built, and those it runs, which `DisplayStep.Node.index` points into.
    private var plannedNodes: (offered: [DisplayNodes.Node], bound: [any ShaderNode]) = ([], [])
    /// Plans blend overlays: the last compile that did not throw built or prepares a candidate with them.
    private(set) var overlays = false

    private let connection: any DisplayConnection
    /// Plans prepared since the last pipeline was built: built even if the runtime still reports them unprepared, so a
    /// preparation that failed ends in `makePipeline` and its error instead of another preparation.
    private var prepared: [DisplayPlan] = []
    /// `overlays` when the first candidate since then needed preparation; restored if every candidate is then
    /// rejected, as `overlays` stays when they are rejected at once.
    private var overlaysBeforePreparation: Bool?
    /// `setNodes` changed them since the current pipeline: its plan may equal a new one but run other nodes.
    private var nodesChanged = false
    /// Offered nodes plans leave out because their pass ran too long, and why (`bypassSlowNodes`); until they are
    /// replaced, or the values they read or their arguments change.
    private var bypassed: [ObjectIdentifier: String] = [:]

    /// What `setNodes` changed.
    enum NodesChange {
        case none
        /// Other nodes, or the same in another order.
        case nodes
        /// The same nodes, of other entries or bypass.
        case instances
        /// The same nodes, some of other arguments: they take them in `configure`.
        case arguments
    }

    init(
        source: StreamSpec,
        nodes: [DisplayNodes.Node],
        runtime: any DisplayRuntime,
        connection: any DisplayConnection
    ) {
        self.source = source
        self.nodes = nodes
        self.runtime = runtime
        supportedSteps = SupportedSteps(runtime.supportedSteps)
        self.connection = connection
    }

    /// Compiles for `target` with `overlays` or, until a pipeline exists and if the runtime rejects that plan, without
    /// them: without a pipeline nothing shows, while a later rejection keeps the current one.
    /// - Returns: `.unchanged` while the target has no size or if the plan is unchanged; `.needsPreparation` with the
    ///   candidate the runtime must prepare first, `overlays` then being the ones it has.
    /// - Throws: What the runtime threw for the last candidate; the current plan stays, and `overlays` are those before
    ///   any candidate needed preparation, so the rejected plan is not compiled again until overlays change.
    func compile(for target: DisplayTarget, overlays: Bool) throws -> Compilation {
        let compilation: Compilation
        let candidateOverlays: Bool
        do {
            (compilation, candidateOverlays) = try candidates(for: target, overlays: overlays)
        } catch {
            if let before = overlaysBeforePreparation { self.overlays = before }
            overlaysBeforePreparation = nil
            throw error
        }
        switch compilation {
        case .unchanged:
            overlaysBeforePreparation = nil
        case .needsPreparation:
            if overlaysBeforePreparation == nil { overlaysBeforePreparation = self.overlays }
        case .built(let made):
            overlaysBeforePreparation = nil
            prepared = []
            nodesChanged = false
            plan = made.plan
            skippedNodes = made.compiled.skipped
            plannedNodes = (nodes, made.compiled.nodes)
            toneMapper = made.compiled.toneMapper
            FlowLog.graph.publish(.info, "display plan: \(made.compiled.cost.passCount) pass(es), \(made.plan.output.size.description)")
        }
        self.overlays = candidateOverlays
        return compilation
    }

    /// Compiles for `source` from now on; returns whether plans may change: more than its `frameRate` and `timeGrid`,
    /// which plans do not depend on, changed.
    func setSource(_ source: StreamSpec) -> Bool {
        var planned = source
        planned.frameRate = self.source.frameRate
        planned.timeGrid = self.source.timeGrid
        let changesPlans = planned != self.source
        self.source = source
        return changesPlans
    }

    /// Compiles with `nodes` from now on; returns what changed. Other nodes, by identity, have the next compile build a
    /// pipeline even for an unchanged plan.
    func setNodes(_ nodes: [DisplayNodes.Node]) -> NodesChange {
        let sameNodes = nodes.count == self.nodes.count && !zip(nodes, self.nodes).contains { $0.node !== $1.node }
        guard !sameNodes || nodes.map(\.instance) != self.nodes.map(\.instance) else { return .none }
        let reargued = nodes.filter { offer in
            self.nodes.first { $0.node === offer.node }.map { $0.instance?.arguments != offer.instance?.arguments } ?? false
        }
        // Before the nodes go, so no new node takes the identity of one bypassed.
        let kept = Set(nodes.map { ObjectIdentifier($0.node) })
        bypassed = bypassed.filter { kept.contains($0.key) }
        self.nodes = nodes
        retry(reargued)
        if sameNodes { return reargued.isEmpty ? .instances : .arguments }
        nodesChanged = true
        // Prepared for the nodes before: the runtime prepares the new ones.
        prepared = []
        return .nodes
    }

    /// Bypasses each module's node whose pass ran longer than `limit` nanoseconds in every one of the latest frames the
    /// runtime timed (`DisplayPassTime.recentMinimum`), and each instance or user shader whose passes in the plan
    /// together did, with all its nodes, which depend on one another (docs/architecture/rendering.md#編譯). Returns
    /// whether it bypassed any: the next compile builds without them.
    func bypassSlowNodes(limit: UInt64) -> Bool {
        // The current plan's times are of nodes since replaced, or of one just bypassed: wait for the next pipeline.
        guard let plan, !nodesChanged else { return false }
        let times = connection.passTimes(for: plan)
        guard times.count == plan.passes.count else { return false }
        var slow: [(node: any RenderNode, reason: String)] = []
        var groups: [GroupTime] = []
        for (index, pass) in plan.passes.enumerated() {
            guard let node = Self.node(of: pass), plannedNodes.bound.indices.contains(node) else { continue }
            let bound = plannedNodes.bound[node]
            guard bypassed[ObjectIdentifier(bound)] == nil, let offer = plannedNodes.offered.first(where: { $0.node === bound }) else { continue }
            let time = times[index]
            if let (group, name) = Self.group(of: offer) {
                let found = groups.firstIndex { $0.group == group } ?? groups.endIndex
                if found == groups.endIndex { groups.append(GroupTime(group: group, name: name, first: bound)) }
                groups[found].add(time)
            } else if time.recentMinimum > limit {
                slow.append((bound, Self.slowReason(bound.descriptor.id, time.recentMinimum, limit: limit)))
            }
        }
        slow += groups.compactMap { group in group.slowReason(limit: limit).map { (group.first, $0) } }
        for (node, reason) in slow {
            bypass(node, reason: reason)
        }
        guard !slow.isEmpty else { return false }
        nodesChanged = true
        return true
    }

    /// Nodes bypassed and retried together.
    private enum BypassGroup: Equatable {
        case instance(Int)
        case userShader(String)
    }

    /// The group of `offer` and its name in reasons; `nil` for a module's node, bypassed alone.
    private static func group(of offer: DisplayNodes.Node) -> (BypassGroup, name: String)? {
        if let instance = offer.instance { return (.instance(instance.entry), instance.type) }
        return offer.node.descriptor.userShader.map { (.userShader($0), $0) }
    }

    /// The nodes of `offers`, with the others of their groups, may run in time now: plans offer them again.
    private func retry(_ offers: [DisplayNodes.Node]) {
        guard !bypassed.isEmpty, !offers.isEmpty else { return }
        let groups = offers.compactMap { Self.group(of: $0)?.0 }
        for offer in nodes {
            let isRetried = offers.contains { $0.node === offer.node } || Self.group(of: offer).map { groups.contains($0.0) } == true
            if isRetried { bypassed[ObjectIdentifier(offer.node)] = nil }
        }
    }

    /// Leaves `node` out of plans, with the other nodes of its group.
    private func bypass(_ node: any RenderNode, reason: String) {
        FlowLog.graph.publish(.error, "display node bypassed: \(reason)")
        let group = nodes.first { $0.node === node }.flatMap { Self.group(of: $0)?.0 }
        for offer in nodes where offer.node === node || group != nil && Self.group(of: offer)?.0 == group {
            bypassed[ObjectIdentifier(offer.node)] = reason
        }
    }

    /// The passes of an instance or a user shader in the current plan (`bypassSlowNodes`). One may spread its time over
    /// passes each within the limit; their minimums need not fall in the same frame, so their sum is a lower bound of its
    /// time in each of the latest frames.
    private struct GroupTime {
        let group: BypassGroup
        /// The instance's type or the user shader's name.
        let name: String
        /// Its first node in the plan, named in the reason of a single pass.
        let first: any ShaderNode
        var passes = 0
        /// The sum of its passes' `DisplayPassTime.recentMinimum`.
        var time: UInt64 = 0
        /// Every pass has a full window: judged only then, so the sum covers them all.
        var timed = true

        mutating func add(_ pass: DisplayPassTime) {
            passes += 1
            time += pass.recentMinimum
            timed = timed && pass.frames >= UInt64(DisplayPassTime.recentFrames)
        }

        /// Why it is bypassed at `limit`, or `nil` if it is not.
        func slowReason(limit: UInt64) -> String? {
            guard timed, time > limit else { return nil }
            guard passes > 1 else { return DisplayCompiler.slowReason(first.descriptor.id, time, limit: limit) }
            return "\(name) took at least \(milliseconds(time)) of GPU time per frame over its \(passes) passes, over the "
                + "\(milliseconds(limit)) a frame shows"
        }
    }

    /// Why `id`, whose pass took at least `time` nanoseconds per frame, is bypassed at `limit`.
    private nonisolated static func slowReason(_ id: String, _ time: UInt64, limit: UInt64) -> String {
        "\(id) took at least \(milliseconds(time)) of GPU time per frame, over the \(milliseconds(limit)) a frame shows"
    }

    /// Index in `makePipeline`'s nodes of the node `pass` runs, if any.
    private static func node(of pass: DisplayPass) -> Int? {
        switch pass {
        case .node(let pass): pass.node.index
        case .fused(let pass): if case .sampler(let node, _) = pass.fetch { node.index } else { nil }
        }
    }

    /// `nanoseconds` in milliseconds to a tenth, e.g. `41.7 ms`.
    private nonisolated static func milliseconds(_ nanoseconds: UInt64) -> String {
        let tenths = (nanoseconds + 50_000) / 100_000
        return "\(tenths / 10).\(tenths % 10) ms"
    }

    /// The runtime prepared `plan` (`DisplayRuntime.preparePipeline`): the next compile builds it.
    func didPrepare(_ plan: DisplayPlan) {
        if !prepared.contains(plan) { prepared.append(plan) }
    }

    /// The first candidate with or, until a pipeline exists, without `overlays`, and whether it has them.
    private func candidates(for target: DisplayTarget, overlays: Bool) throws -> (Compilation, overlays: Bool) {
        do {
            return try (makePipeline(for: input(target, overlays: overlays)), overlays)
        } catch where overlays && plan == nil && !(error is DisplayGraphError) {
            FlowLog.graph.failure(.error, "display pipeline with overlays failed", error)
            return try (makePipeline(for: input(target, overlays: false)), false)
        }
    }

    private func input(_ target: DisplayTarget, overlays: Bool) -> DisplayGraphInput {
        DisplayGraphInput(source: source, options: options.render, target: target, overlay: overlays)
    }

    /// A pipeline for `input`'s plan with modules' nodes or, if the runtime rejects them, without; `.unchanged` if
    /// `input` does not compile (the target has no size yet) or its plan is the current one.
    /// - Throws: `DisplayGraphError.unsupportedStep` if the plan needs a step the runtime lacks.
    private func makePipeline(for input: DisplayGraphInput) throws -> Compilation {
        let running = bypassed.isEmpty ? nodes : nodes.filter { bypassed[ObjectIdentifier($0.node)] == nil }
        let offered = running.isEmpty ? nil : DisplayNodes(runtime: runtime.id, offered: running, properties: options.nodeProperties)
        guard let compiled = try compile(input, nodes: offered) else { return .unchanged }
        guard !isCurrent(compiled) else {
            // The current pipeline runs it: what changed is which entries its nodes are of, or why others are left out.
            plannedNodes.offered = nodes
            skippedNodes = compiled.skipped
            return .unchanged
        }
        for node in compiled.skipped {
            FlowLog.graph.publish(.info, "display node left out: \(node.description)")
        }
        do {
            return try build(compiled)
        } catch where !compiled.nodes.isEmpty {
            FlowLog.graph.failure(.error, "display pipeline with nodes failed", error)
            guard var plain = try compile(input), !isCurrent(plain) else { return .unchanged }
            plain.skipped = compiled.nodes.map { SkippedNode($0, reason: "pipeline failed: \(error)") } + compiled.skipped
            return try build(plain)
        }
    }

    /// Whether the current pipeline runs `compiled`: the same plan with the same nodes, by identity, in the same order.
    private func isCurrent(_ compiled: DisplayGraph.Compiled) -> Bool {
        let bound = plannedNodes.bound
        return !nodesChanged && compiled.plan == plan && compiled.nodes.count == bound.count
            && !zip(compiled.nodes, bound).contains { $0 !== $1 }
    }

    /// `input`'s plan; `nil` if it does not compile otherwise (the target has no size yet).
    /// - Throws: `DisplayGraphError.unsupportedStep`, which rejects the plan with why, also before the target has a size.
    private func compile(_ input: DisplayGraphInput, nodes: DisplayNodes? = nil) throws(DisplayGraphError) -> DisplayGraph.Compiled? {
        do {
            return try DisplayGraph.compile(input, nodes: nodes, supportedSteps: supportedSteps)
        } catch .unsupportedStep(let kind) {
            throw .unsupportedStep(kind)
        } catch .emptyOutput {
            // The steps do not depend on the size: a plan the runtime cannot run fails the load now, not at the first layout.
            var sized = input
            sized.outputSize = PixelSize(width: 1, height: 1)
            if case .unsupportedStep(let kind)? = Self.failure(of: sized, supportedSteps: supportedSteps) { throw .unsupportedStep(kind) }
            return nil
        } catch {
            return nil
        }
    }

    private nonisolated static func failure(of input: DisplayGraphInput, supportedSteps: SupportedSteps) -> DisplayGraphError? {
        do {
            _ = try DisplayGraph.compile(input, supportedSteps: supportedSteps)
            return nil
        } catch {
            return error
        }
    }

    /// `PlayerStatistics.nodes` of the Display Graph: the nodes offered to the current plan in the order it runs them,
    /// each in its pass or left out with why; empty until a plan exists.
    var nodeStatuses: [PlayerStatistics.NodeStatus] {
        guard let plan, !plannedNodes.offered.isEmpty else { return [] }
        var passes: [Int: Int] = [:]
        for (index, pass) in plan.passes.enumerated() {
            if let node = Self.node(of: pass) { passes[node] = index }
        }
        let times = connection.passTimes(for: plan)
        var skipped = skippedNodes
        var statuses: [(order: StatusOrder, status: PlayerStatistics.NodeStatus)] = []
        for offer in plannedNodes.offered {
            let node = offer.node
            guard case .display(let hook) = node.descriptor.placement else { continue }
            let userOrder = node.descriptor.userOrder
            let entry = offer.instance?.entry ?? userOrder
            var status = PlayerStatistics.NodeStatus(id: node.descriptor.id, position: .display(hook: hook.description, entry: entry))
            status.type = offer.instance?.type
            status.userShader = node.descriptor.userShader
            if let reason = bypassed[ObjectIdentifier(node)] {
                status.bypassReason = reason
            } else if let index = plannedNodes.bound.firstIndex(where: { $0 === node }) {
                let pass = passes[index]
                status.pass = pass
                if let pass, times.indices.contains(pass) {
                    status.gpuFrames = times[pass].frames
                    status.gpuTime = times[pass].time
                }
                if let pass, case .fused = plan.passes[pass] { status.sharesPass = true }
            } else if let index = skipped.firstIndex(where: { $0.node == ObjectIdentifier(node) }) {
                status.skippedReason = skipped.remove(at: index).reason
            }
            let rank = offer.instance != nil ? 2 : userOrder != nil ? 1 : 0
            statuses.append((StatusOrder(hook: hook, rank: rank, entry: entry ?? 0), status))
        }
        // As `NodeScheduler` orders them: by hook, then modules' nodes, the user shaders', and the instances' in order.
        return statuses.enumerated().sorted { lhs, rhs in
            let (left, right) = (lhs.element.order, rhs.element.order)
            return (left.hook, left.rank, left.entry, lhs.offset) < (right.hook, right.rank, right.entry, rhs.offset)
        }.map(\.element.status)
    }

    /// Where `nodeStatuses` lists a node, as `NodeScheduler` orders them.
    private struct StatusOrder {
        var hook: Hook
        /// Modules' nodes (0), the user shaders' (1), the instances' (2).
        var rank: Int
        var entry: Int
    }

    /// `compiled`'s pipeline, made only once the runtime has prepared it.
    private func build(_ compiled: DisplayGraph.Compiled) throws -> Compilation {
        let plan = compiled.plan
        guard prepared.contains(plan) || runtime.isPipelinePrepared(for: plan, nodes: compiled.nodes) else {
            return .needsPreparation(compiled)
        }
        return try .built(PlannedPipeline(compiled: compiled, pipeline: connection.makePipeline(plan, nodes: compiled.nodes)))
    }
}
