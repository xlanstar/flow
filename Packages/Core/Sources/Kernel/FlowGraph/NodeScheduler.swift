public import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI

/// Modules' nodes offered to the Display Graph, for the runtime that will run the plan.
public struct DisplayNodes: Sendable {
    /// An offered node and where it comes from.
    public struct Node: Sendable {
        public var node: any RenderNode
        /// The entry of `render.display-nodes` its `NodeType` made it for; `nil` for a node a module registers itself.
        public var instance: Instance?
        /// Who registered a node without `instance`, e.g. its module's id: the scope of the textures it saves
        /// (docs/architecture/rendering.md#texture-table).
        public var owner: String?

        public init(_ node: any RenderNode, instance: Instance? = nil, owner: String? = nil) {
            self.node = node
            self.instance = instance
            self.owner = owner
        }
    }

    /// An entry of `render.display-nodes`.
    public struct Instance: Sendable, Equatable {
        /// Its index in the list.
        public var entry: Int
        /// Its `NodeType` id.
        public var type: String
        /// What `make` or `update` got, for `NodeContext.arguments`.
        public var arguments: [String: PropertyValue]
        /// The user bypassed it: its nodes are left out.
        public var isBypassed: Bool

        public init(entry: Int, type: String, arguments: [String: PropertyValue] = [:], isBypassed: Bool = false) {
            self.entry = entry
            self.type = type
            self.arguments = arguments
            self.isBypassed = isBypassed
        }
    }

    /// The `DisplayRuntime` of the presenter; nodes of other runtimes are left out.
    public var runtime: RuntimeID
    /// Nodes modules register themselves in preference order, within a hook running in this order with the first
    /// taking an exclusive hook; then the instances' in list order.
    public var nodes: [Node]
    /// Values of the properties the nodes read (`NodeDescriptor.properties`); a name not registered is missing.
    public var properties: [String: PropertyValue]

    /// `nodes` of no instance or owner.
    public init(runtime: RuntimeID, nodes: [any RenderNode], properties: [String: PropertyValue] = [:]) {
        self.init(runtime: runtime, offered: nodes.map { Node($0) }, properties: properties)
    }

    public init(runtime: RuntimeID, offered: [Node], properties: [String: PropertyValue] = [:]) {
        self.runtime = runtime
        nodes = offered
        self.properties = properties
    }

    /// Every name of `NodeDescriptor.properties` of `nodes`, once, in order.
    public static func propertyNames(of nodes: [any RenderNode]) -> [String] {
        var names: [String] = []
        for node in nodes {
            for name in node.descriptor.properties where !names.contains(name) {
                names.append(name)
            }
        }
        return names
    }
}

/// An offered node the plan leaves out.
public struct SkippedNode: Sendable, Hashable, CustomStringConvertible {
    public var id: String
    /// Short English phrase for logs.
    public var reason: String
    /// The node, telling apart nodes of one id, e.g. of two instances of a type.
    public var node: ObjectIdentifier

    public init(_ node: any RenderNode, reason: String) {
        id = node.descriptor.id
        self.reason = reason
        self.node = ObjectIdentifier(node)
    }

    public var description: String { "\(id): \(reason)" }
}

/// Where the names a node saves and binds resolve first (docs/architecture/rendering.md#texture-table).
enum TextureScope: Equatable {
    /// An entry of `render.display-nodes`.
    case instance(Int)
    /// What a node of no instance shares with the others its owner registered.
    case owner(String?)
}

/// Binds offered nodes at the hooks `StepBuilder` reaches (docs/architecture/rendering.md#hook-points): orders them by
/// hook, gives an exclusive hook to its first node that binds, configures each from the spec at its hook, and leaves out
/// what does not bind.
struct NodeScheduler {
    /// A node bound at a hook.
    struct BoundNode {
        var step: DisplayStep.Node
        var output: NodeSpec
        /// What `NodeDescriptor.bindings` name.
        var bindings: [PictureRef]
        /// `NodeDescriptor.savedTexture`.
        var savedTexture: DisplayTextureName?
        var scope: TextureScope
        /// `NodeTextures.scratch`.
        var scratch: [ScratchTexture]
    }

    /// A texture a node can bind (docs/architecture/rendering.md#texture-table).
    struct BindableTexture {
        var ref: PictureRef
        var spec: NodeSpec
    }

    /// A node still to place.
    private struct Pending {
        var node: any ShaderNode
        var hook: Hook
        /// `NodeContext.arguments`.
        var arguments: [String: PropertyValue] = [:]
        var scope: TextureScope
        /// Within a hook: modules' nodes (`nil`) in preference order, then the instances' by entry.
        var entry: Int?
    }

    /// Nodes still to place, in hook order, then modules' nodes in preference order, then the instances' by entry.
    private var pending: [Pending] = []
    /// What `DisplayStep.Node.index` points into.
    private(set) var bound: [any ShaderNode] = []
    /// `NodeTextures.state` of each of `bound`.
    private(set) var states: [(any NodeState)?] = []
    private(set) var skipped: [SkippedNode] = []
    /// `NodeContext.nativeSize`: `StepBuilder` keeps it at what the nodes that resize `NATIVE` wrote.
    var nativeSize: PixelSize
    /// `NodeContext.scaledSize`.
    let scaledSize: PixelSize
    let outputSize: PixelSize
    /// `DisplayNodes.properties`.
    let properties: [String: PropertyValue]
    /// Its `choice(at:)` picks the nodes of exclusive hooks.
    let options: RenderOptions
    /// `NodeContext.sourcePeak` and `targetPeak` at `tonemap`.
    let toneMapPeaks: (source: Double, target: Double?)?

    /// `offered` `nil`: no nodes, so every hook keeps its built-in steps.
    init(
        _ offered: DisplayNodes?,
        nativeSize: PixelSize,
        scaledSize: PixelSize,
        outputSize: PixelSize,
        options: RenderOptions,
        toneMapPeaks: (source: Double, target: Double?)?
    ) {
        self.nativeSize = nativeSize
        self.scaledSize = scaledSize
        self.outputSize = outputSize
        properties = offered?.properties ?? [String: PropertyValue]()
        self.options = options
        self.toneMapPeaks = toneMapPeaks
        guard let offered else { return }
        var pending: [Pending] = []
        for offer in offered.nodes {
            let node = offer.node
            func skip(_ reason: String) {
                skipped.append(SkippedNode(node, reason: reason))
            }
            if offer.instance?.isBypassed == true {
                skip(PlayerStatistics.NodeStatus.bypassedByUser)
            } else if node.runtime != offered.runtime {
                skip("runs on \(node.runtime), not \(offered.runtime)")
            } else if let hook = node.displayHook, let shader = node as? any ShaderNode {
                if let instance = offer.instance {
                    // A single choice is a menu of fixed nodes, not a list (docs/architecture/rendering.md#hook-points).
                    if let choice = options.choice(at: hook) {
                        skip("\(choice.property) chooses the node at \(hook)")
                    } else {
                        let entry = instance.entry
                        pending.append(Pending(node: shader, hook: hook, arguments: instance.arguments, scope: .instance(entry), entry: entry))
                    }
                } else {
                    pending.append(Pending(node: shader, hook: hook, scope: .owner(offer.owner)))
                }
            } else {
                skip(node.displayHook == nil ? "placed in the Frame Graph" : "not a shader node")
            }
        }
        // Stable: equal nodes keep the offered order.
        self.pending = pending.enumerated().sorted { lhs, rhs in
            let (left, right) = (lhs.element, rhs.element)
            return (left.hook, left.entry ?? -1, lhs.offset) < (right.hook, right.entry ?? -1, rhs.offset)
        }.map(\.element)
    }

    /// Nodes still to place.
    var pendingCount: Int {
        pending.count
    }

    /// Whether a node at `.scale` may take the hook; it may still fail to bind.
    var offersScaler: Bool {
        guard let choice = options.choice(at: .scale) else { return false }
        return pending.contains { $0.hook == .scale && choice.candidates.contains($0.node.descriptor.id) }
    }

    /// Leaves out every node at `hook`, which has nothing to do, e.g. `scale` at 1:1.
    mutating func leaveOut(_ hook: Hook, reason: String) {
        while let next = take(hook) {
            skipped.append(SkippedNode(next.node, reason: reason))
        }
    }

    /// Leaves out every node at `hook` before any hook is reached: one the plan never reaches, whose reason `finish` would
    /// not tell.
    mutating func leaveOut(every hook: Hook, reason: String) {
        for next in pending where next.hook == hook {
            skipped.append(SkippedNode(next.node, reason: reason))
        }
        pending.removeAll { $0.hook == hook }
    }

    /// Whether a node still to place is at `hook`.
    func hasPending(at hook: Hook) -> Bool {
        pending.contains { $0.hook == hook }
    }

    /// Whether a node still to place, at `hook` or after it, binds `name`; at an exclusive hook, only one the choice
    /// lets take it.
    func binds(_ name: DisplayTextureName, after hook: Hook) -> Bool {
        pending.contains { next in
            let descriptor = next.node.descriptor
            guard next.hook >= hook, descriptor.bindings.contains(name) else { return false }
            return options.choice(at: next.hook)?.candidates.contains(descriptor.id) ?? true
        }
    }

    /// The next node at `hook` that binds, reading `input` in `space` (`nil`: one no node names, e.g. sigmoid light),
    /// with the textures `resolve` finds for its bindings in its scope; `nil` when none is left.
    mutating func bindNext(
        at hook: Hook,
        input: NodeSpec,
        space: NodeColorSpace?,
        resolve: (DisplayTextureName, TextureScope) -> BindableTexture?
    ) -> BoundNode? {
        // Every hook asks, so a plan without nodes returns here.
        guard !pending.isEmpty else { return nil }
        let choice = options.choice(at: hook)
        while let next = take(hook) {
            let node = next.node
            let descriptor = node.descriptor
            let id = descriptor.id
            if let choice, !choice.candidates.contains(id) {
                skipped.append(SkippedNode(node, reason: "\(choice.property) is not \(id)"))
                continue
            }
            var bindings: [DisplayTextureName: NodeSpec] = [:]
            var refs: [PictureRef] = []
            for name in descriptor.bindings {
                guard let texture = resolve(name, next.scope) else { break }
                bindings[name] = texture.spec
                refs.append(texture.ref)
            }
            if refs.count < descriptor.bindings.count {
                skipped.append(SkippedNode(node, reason: "binds \(descriptor.bindings[refs.count]), which is not available"))
                continue
            }
            guard let textures = configure(next, input: input, space: space, bindings: bindings) else { continue }
            if hook.isExclusive { drop(hook, takenBy: id) }
            let step = DisplayStep.Node(
                index: bound.count,
                id: descriptor.id,
                isSampler: descriptor.isSampler,
                readsInput: descriptor.readsInput
            )
            bound.append(node)
            states.append(textures.state)
            return BoundNode(
                step: step,
                output: textures.output,
                bindings: refs,
                savedTexture: descriptor.savedTexture,
                scope: next.scope,
                scratch: textures.scratch
            )
        }
        return nil
    }

    /// Leaves out the nodes no hook reached, e.g. `tonemap` while the compositor tone maps.
    mutating func finish() {
        for next in pending {
            skipped.append(SkippedNode(next.node, reason: "\(next.hook) is not available"))
        }
        pending.removeAll()
    }

    /// Next pending node at `hook`.
    private mutating func take(_ hook: Hook) -> Pending? {
        // Hooks come in order, so earlier ones were never available.
        while let first = pending.first, first.hook < hook {
            skipped.append(SkippedNode(first.node, reason: "\(first.hook) is not available"))
            pending.removeFirst()
        }
        guard let first = pending.first, first.hook == hook else { return nil }
        pending.removeFirst()
        return first
    }

    private mutating func drop(_ hook: Hook, takenBy id: String) {
        while let next = take(hook) {
            skipped.append(SkippedNode(next.node, reason: "\(hook) is taken by \(id)"))
        }
    }

    /// Why a node of `descriptor` cannot bind at `hook` in `space`, before it configures; `nil` if it may.
    private static func problem(_ descriptor: NodeDescriptor, at hook: Hook, space: NodeColorSpace?) -> String? {
        if let needed = descriptor.colorSpace, needed != space { return "needs \(needed) at \(hook)" }
        // A sampler is a fetch of one texture; the picture of an exclusive hook is what its node writes.
        if descriptor.isSampler, !descriptor.bindings.isEmpty || descriptor.savedTexture != nil {
            return "a sampler binds or saves no texture"
        }
        // A sampler's pass reads its input as R'G'B', without a decoded plane's multiplier.
        if descriptor.isSampler, hook < .main { return "a sampler runs from main on" }
        guard let saved = descriptor.savedTexture else { return nil }
        if hook.isExclusive { return "saves at \(hook), which it replaces" }
        return saved.decodedPlane == nil ? nil : "saves as decoded plane \(saved)"
    }

    /// What `next` writes, if it binds at its hook (docs/architecture/rendering.md#hook-points).
    private mutating func configure(
        _ next: Pending,
        input: NodeSpec,
        space: NodeColorSpace?,
        bindings: [DisplayTextureName: NodeSpec]
    ) -> NodeTextures? {
        let (node, hook) = (next.node, next.hook)
        let descriptor = node.descriptor
        func skip(_ reason: String) -> NodeTextures? {
            skipped.append(SkippedNode(node, reason: reason))
            return nil
        }
        if let problem = Self.problem(descriptor, at: hook, space: space) { return skip(problem) }
        let textures: NodeTextures
        do {
            let values = properties.filter { descriptor.properties.contains($0.key) }
            let peaks = hook == .tonemap ? toneMapPeaks : nil
            textures = try node.configure(input: input, context: NodeContext(
                hook: hook,
                nativeSize: nativeSize,
                scaledSize: scaledSize,
                properties: values,
                sourcePeak: peaks?.source,
                targetPeak: peaks?.target,
                bindings: bindings,
                arguments: next.arguments
            ))
        } catch {
            return skip("configure failed: \(error)")
        }
        if let problem = problem(textures, of: descriptor, input: input, at: hook) { return skip(problem) }
        return textures
    }

    /// Why the plan cannot run a node of `descriptor` that writes `textures` for `input` at `hook`; `nil` if it can.
    private func problem(_ textures: NodeTextures, of descriptor: NodeDescriptor, input: NodeSpec, at hook: Hook) -> String? {
        let output = textures.output
        if output.texture.size.isEmpty { return "empty output" }
        if textures.scratch.contains(where: \.size.isEmpty) { return "empty scratch texture" }
        // A sampler runs inside a pass of the runtime's.
        if descriptor.isSampler, !textures.scratch.isEmpty { return "a sampler has no scratch textures" }
        if descriptor.isPointwise, output.texture.size != input.texture.size || output.transform != input.transform {
            return "pointwise but resamples"
        }
        // A saved texture leaves the picture as it was, so its size, offset, and format are free.
        if descriptor.savedTexture != nil { return nil }
        // Later steps would read 0 for the channels the texture lacks.
        let format = output.texture.pixelFormat
        if format.channelCount < hook.channelCount {
            return "writes \(format), but the picture at \(hook) has \(hook.channelCount) channels"
        }
        // After `scale` every pass works at the output size, which the placement already fixed.
        if hook == .scale, output.texture.size != scaledSize { return "scales to \(output.texture.size), not \(scaledSize)" }
        // The `scale` step places a sampler's output directly; nothing reads an offset.
        if hook == .scale, descriptor.isSampler, output.transform != .identity { return "sampler with an offset" }
        if hook > .scale, output.texture.size != outputSize || output.transform != .identity {
            return "changes the output size or offset"
        }
        return nil
    }
}

extension Hook {
    /// Channels of the picture at the hook that later steps read; its alpha is always 1.
    fileprivate var channelCount: Int {
        switch plane {
        case .luma, .alpha: 1
        case .chroma: 2
        case .rgb, .xyz, nil: 3
        }
    }
}

extension RenderNode {
    /// Display Graph hook of its placement; `nil` in the Frame Graph.
    var displayHook: Hook? {
        switch descriptor.placement {
        case .frame: nil
        case .display(let hook): hook
        }
    }
}
