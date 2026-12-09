public import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI

/// Modules' nodes offered to the Display Graph, for the runtime that will run the plan.
public struct DisplayNodes: Sendable {
    /// The `DisplayRuntime` of the presenter; nodes of other runtimes are left out.
    public var runtime: RuntimeID
    /// In preference order: within a hook they run in this order, and the first takes an exclusive hook.
    public var nodes: [any RenderNode]
    /// Values of the properties the nodes read (`NodeDescriptor.properties`); a name not registered is missing.
    public var properties: [String: PropertyValue]

    public init(runtime: RuntimeID, nodes: [any RenderNode], properties: [String: PropertyValue] = [:]) {
        self.runtime = runtime
        self.nodes = nodes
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

    public init(id: String, reason: String) {
        self.id = id
        self.reason = reason
    }

    public var description: String { "\(id): \(reason)" }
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
        /// `NodeTextures.scratch`.
        var scratch: [ScratchTexture]
    }

    /// A texture a node can bind (docs/architecture/rendering.md#紋理表).
    struct BindableTexture {
        var ref: PictureRef
        var spec: NodeSpec
    }

    /// Nodes still to place, in hook order, then preference order.
    private var pending: [any ShaderNode] = []
    /// What `DisplayStep.Node.index` points into.
    private(set) var bound: [any ShaderNode] = []
    private(set) var skipped: [SkippedNode] = []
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
        scaledSize: PixelSize,
        outputSize: PixelSize,
        options: RenderOptions,
        toneMapPeaks: (source: Double, target: Double?)?
    ) {
        self.scaledSize = scaledSize
        self.outputSize = outputSize
        properties = offered?.properties ?? [String: PropertyValue]()
        self.options = options
        self.toneMapPeaks = toneMapPeaks
        guard let offered else { return }
        var pending: [any ShaderNode] = []
        for node in offered.nodes {
            if node.runtime != offered.runtime {
                skipped.append(SkippedNode(id: node.descriptor.id, reason: "runs on \(node.runtime), not \(offered.runtime)"))
            } else if node.displayHook == nil {
                skipped.append(SkippedNode(id: node.descriptor.id, reason: "placed in the Frame Graph"))
            } else if let node = node as? any ShaderNode {
                pending.append(node)
            } else {
                skipped.append(SkippedNode(id: node.descriptor.id, reason: "not a shader node"))
            }
        }
        // Stable: within a hook, modules' nodes in preference order, then the user's in their order.
        self.pending = pending.enumerated().sorted { lhs, rhs in
            (lhs.element.hook, lhs.element.userRank, lhs.offset) < (rhs.element.hook, rhs.element.userRank, rhs.offset)
        }.map(\.element)
    }

    /// Nodes still to place.
    var pendingCount: Int {
        pending.count
    }

    /// Whether a node at `.scale` may take the hook; it may still fail to bind.
    var offersScaler: Bool {
        guard let choice = options.choice(at: .scale) else { return false }
        return pending.contains { $0.hook == .scale && choice.candidates.contains($0.descriptor.id) }
    }

    /// Leaves out every node at `hook`, which has nothing to do, e.g. `scale` at 1:1.
    mutating func leaveOut(_ hook: Hook, reason: String) {
        while let node = take(hook) {
            skipped.append(SkippedNode(id: node.descriptor.id, reason: reason))
        }
    }

    /// Leaves out every node at `hook` before any hook is reached: one the plan never reaches, whose reason `finish` would
    /// not tell.
    mutating func leaveOut(every hook: Hook, reason: String) {
        for node in pending where node.hook == hook {
            skipped.append(SkippedNode(id: node.descriptor.id, reason: reason))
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
        pending.contains { node in
            let descriptor = node.descriptor
            guard node.hook >= hook, descriptor.bindings.contains(name) else { return false }
            return options.choice(at: node.hook)?.candidates.contains(descriptor.id) ?? true
        }
    }

    /// The next node at `hook` that binds, reading `input` in `space` (`nil`: one no node names, e.g. sigmoid light),
    /// with the textures `resolve` finds for its bindings; `nil` when none is left.
    mutating func bindNext(
        at hook: Hook,
        input: NodeSpec,
        space: NodeColorSpace?,
        resolve: (DisplayTextureName) -> BindableTexture?
    ) -> BoundNode? {
        // Every hook asks, so a plan without nodes returns here.
        guard !pending.isEmpty else { return nil }
        let choice = options.choice(at: hook)
        while let node = take(hook) {
            let id = node.descriptor.id
            if let choice, !choice.candidates.contains(id) {
                skipped.append(SkippedNode(id: id, reason: "\(choice.property) is not \(id)"))
                continue
            }
            let descriptor = node.descriptor
            var bindings: [DisplayTextureName: NodeSpec] = [:]
            var refs: [PictureRef] = []
            for name in descriptor.bindings {
                guard let texture = resolve(name) else { break }
                bindings[name] = texture.spec
                refs.append(texture.ref)
            }
            if refs.count < descriptor.bindings.count {
                skipped.append(SkippedNode(id: id, reason: "binds \(descriptor.bindings[refs.count]), which is not available"))
                continue
            }
            guard let textures = configure(node, at: hook, input: input, space: space, bindings: bindings) else { continue }
            if hook.isExclusive { drop(hook, takenBy: id) }
            let step = DisplayStep.Node(
                index: bound.count,
                id: descriptor.id,
                isSampler: descriptor.isSampler,
                readsInput: descriptor.readsInput
            )
            bound.append(node)
            return BoundNode(
                step: step,
                output: textures.output,
                bindings: refs,
                savedTexture: descriptor.savedTexture,
                scratch: textures.scratch
            )
        }
        return nil
    }

    /// Leaves out the nodes no hook reached, e.g. `tonemap` while the compositor tone maps.
    mutating func finish() {
        for node in pending {
            skipped.append(SkippedNode(id: node.descriptor.id, reason: "\(node.hook) is not available"))
        }
        pending.removeAll()
    }

    /// Next pending node at `hook`.
    private mutating func take(_ hook: Hook) -> (any ShaderNode)? {
        // Hooks come in order, so earlier ones were never available.
        while let first = pending.first, first.hook < hook {
            skipped.append(SkippedNode(id: first.descriptor.id, reason: "\(first.hook) is not available"))
            pending.removeFirst()
        }
        guard let first = pending.first, first.hook == hook else { return nil }
        pending.removeFirst()
        return first
    }

    private mutating func drop(_ hook: Hook, takenBy id: String) {
        while let node = take(hook) {
            skipped.append(SkippedNode(id: node.descriptor.id, reason: "\(hook) is taken by \(id)"))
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

    /// What `node` writes, if it binds at `hook` (docs/architecture/rendering.md#hook-points).
    private mutating func configure(
        _ node: any ShaderNode,
        at hook: Hook,
        input: NodeSpec,
        space: NodeColorSpace?,
        bindings: [DisplayTextureName: NodeSpec]
    ) -> NodeTextures? {
        let descriptor = node.descriptor
        func skip(_ reason: String) -> NodeTextures? {
            skipped.append(SkippedNode(id: descriptor.id, reason: reason))
            return nil
        }
        if let problem = Self.problem(descriptor, at: hook, space: space) { return skip(problem) }
        let textures: NodeTextures
        do {
            let values = properties.filter { descriptor.properties.contains($0.key) }
            let peaks = hook == .tonemap ? toneMapPeaks : nil
            textures = try node.configure(input: input, context: NodeContext(
                hook: hook,
                scaledSize: scaledSize,
                properties: values,
                sourcePeak: peaks?.source,
                targetPeak: peaks?.target,
                bindings: bindings
            ))
        } catch {
            return skip("configure failed: \(error)")
        }
        let output = textures.output
        if output.texture.size.isEmpty { return skip("empty output") }
        if textures.scratch.contains(where: \.size.isEmpty) { return skip("empty scratch texture") }
        // A sampler runs inside a pass of the runtime's.
        if descriptor.isSampler, !textures.scratch.isEmpty { return skip("a sampler has no scratch textures") }
        if descriptor.isPointwise, output.texture.size != input.texture.size || output.transform != input.transform {
            return skip("pointwise but resamples")
        }
        // A saved texture leaves the picture as it was, so its size and offset are free.
        if descriptor.savedTexture != nil { return textures }
        // After `scale` every pass works at the output size, which the placement already fixed.
        if hook == .scale, output.texture.size != scaledSize { return skip("scales to \(output.texture.size), not \(scaledSize)") }
        // The `scale` step places a sampler's output directly; nothing reads an offset.
        if hook == .scale, descriptor.isSampler, output.transform != .identity { return skip("sampler with an offset") }
        if hook > .scale, output.texture.size != outputSize || output.transform != .identity {
            return skip("changes the output size or offset")
        }
        return textures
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

    /// `displayHook` of a node `NodeScheduler` keeps: it leaves out the others.
    fileprivate var hook: Hook {
        guard let displayHook else { preconditionFailure("\(descriptor.id) is not a Display Graph node") }
        return displayHook
    }

    /// Orders it within its hook: a module's node before the user's.
    fileprivate var userRank: Int {
        descriptor.userOrder ?? -1
    }
}
