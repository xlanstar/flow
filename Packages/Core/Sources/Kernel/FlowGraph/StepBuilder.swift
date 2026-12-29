import FlowMedia
import FlowModuleAPI

/// Lists the Display Graph's steps in hook order (docs/architecture/rendering.md#hook-points): the built-in steps, a
/// marker at each hook the picture reaches that names it (`Hook.namesPicture`), and after each hook the nodes
/// `scheduler` binds there, each reading `spec`.
struct StepBuilder {
    /// A picture of the texture namespace (docs/architecture/rendering.md#texture-table): a plane, or the picture as a hook or a
    /// saving node left it.
    typealias Picture = NodeScheduler.BindableTexture

    private(set) var entries: [StepEntry] = []
    /// The picture as the next node reads it.
    var spec: NodeSpec
    private(set) var scheduler: NodeScheduler
    /// The sampler that took `scale`: the `scale` step's filter.
    private(set) var scaleSampler: DisplayStep.Node?
    // Initializers, not empty literals, which call the literal initializers on every compile.
    /// Steps a pass ends with, as a later step reads what they wrote.
    private(set) var cuts = Set<Int>()
    /// What steps read and write apart from the picture, by index into `entries`.
    private(set) var references = [Int: StepReferences]()
    /// What later nodes bind by name: each hook's picture, and what a node saved last under a name.
    private var namespace = [DisplayTextureName: Picture]()
    /// What nodes saved under names other than a hook's, by scope, latest last; a node binds its scope's first.
    private var scoped = [(scope: TextureScope, name: DisplayTextureName, picture: Picture)]()

    /// At most 12 built-in steps and 11 hooks.
    private static let builtInCapacity = 23

    init(scheduler: NodeScheduler, spec: NodeSpec) {
        self.scheduler = scheduler
        self.spec = spec
        // So a compile allocates the list once.
        entries.reserveCapacity(Self.builtInCapacity + scheduler.pendingCount)
    }

    mutating func append(_ step: LogicalStep, references: StepReferences? = nil) {
        if let references { self.references[entries.count] = references }
        // A built-in step after a node writes its own format, whatever the node's.
        if references?.output == nil { spec.texture.pixelFormat = step.format }
        entries.append(.step(step))
    }

    /// Marks `hook` and appends the nodes that bind there, each reading the spec the one before wrote, in `space`
    /// (`nil`: one no node names, e.g. sigmoid light). Returns the last of them.
    @discardableResult
    mutating func hook(_ hook: Hook, space: NodeColorSpace? = .nonlinearRGB) -> DisplayStep.Node? {
        assert(lastHook.map { $0 < hook } ?? true, "Hooks come in order")
        mark(hook)
        // Without nodes left nothing binds here or later: a plan without nodes only marks its hooks.
        guard scheduler.pendingCount > 0 else { return nil }
        return bindNodes(at: hook, space: space)
    }

    /// The nodes of `hook(_:space:)`; apart, so a plan without nodes runs only the marker inline.
    private mutating func bindNodes(at hook: Hook, space: NodeColorSpace?) -> DisplayStep.Node? {
        let name = hook.boundTexture
        if let name, let last = lastPictureStepIndex { namespace[name] = Picture(ref: .step(last), spec: spec) }
        var last: DisplayStep.Node?
        while let node = bindNext(at: hook, input: spec, space: space) {
            last = node.step
            let isSampler = node.step.isSampler
            if isSampler, hook == .scale {
                // The `scale` step runs it as its filter (`DisplayGraph.scale`).
                scaleSampler = node.step
                continue
            }
            // A sampler fetches a texture, so it starts a pass the steps after it join.
            append(node, input: nil)
            if node.savedTexture == nil {
                spec = node.output
                if let name, let index = lastStepIndex { namespace[name] = Picture(ref: .step(index), spec: spec) }
            }
        }
        return last
    }

    /// Marks plane hook `hook` and appends the nodes that bind there, each reading `plane` as the one before left it,
    /// and writing the hook's texture. Returns `plane` after them.
    mutating func planeHook(_ hook: Hook, _ plane: Picture) -> Picture {
        assert(lastHook.map { $0 < hook } ?? true, "Hooks come in order")
        mark(hook)
        var plane = plane
        if let name = hook.boundTexture { namespace[name] = plane }
        while let node = bindNext(at: hook, input: plane.spec, space: .yCbCr) {
            append(node, input: plane.ref, output: hook.boundTexture)
            if node.savedTexture == nil, let index = lastStepIndex {
                plane = Picture(ref: .step(index), spec: node.output)
                if hook == .plane(.luma) || hook == .native { scheduler.nativeSize = node.output.texture.size }
                if let name = hook.boundTexture { namespace[name] = plane }
            }
        }
        return plane
    }

    /// Appends a step that reads `planes` and writes `name` apart from the picture; returns what it wrote.
    mutating func appendPlanes(_ step: LogicalStep, planes: PlaneRefs, writing name: DisplayTextureName) -> Picture {
        for case .step(let index) in planes.refs {
            cuts.insert(index)
        }
        append(step, references: StepReferences(planes: planes, output: name))
        let index = entries.count - 1
        let picture = Picture(ref: .step(index), spec: NodeSpec(texture: TextureSpec(size: step.size, pixelFormat: step.format), transform: step.transform))
        namespace[name] = picture
        return picture
    }

    /// Lets later nodes bind `picture` by `name`, without a step: a decoded plane.
    mutating func name(_ name: DisplayTextureName, _ picture: Picture) {
        namespace[name] = picture
    }

    /// Leaves out every node at `hook`, which has nothing to do there.
    mutating func leaveOut(_ hook: Hook, reason: String) {
        scheduler.leaveOut(hook, reason: reason)
    }

    /// Leaves out every node at `hook`, which the plan never reaches, before any hook is reached.
    mutating func leaveOut(every hook: Hook, reason: String) {
        scheduler.leaveOut(every: hook, reason: reason)
    }

    /// Leaves out the nodes no hook reached.
    mutating func finish() {
        scheduler.finish()
    }

    /// Whether the last step writes the picture, not a texture apart from it.
    var lastStepWritesPicture: Bool {
        lastStepIndex.map { references[$0]?.output == nil } ?? false
    }

    /// The last step, past the markers after it.
    var lastStep: LogicalStep? {
        lastStepIndex.flatMap { index in
            if case .step(let step) = entries[index] { step } else { nil }
        }
    }

    /// The last step that writes the picture, past saving nodes and planes, which write textures apart from it.
    private var lastPictureStepIndex: Int? {
        entries.indices.last { index in
            guard case .step = entries[index] else { return false }
            return references[index]?.output == nil
        }
    }

    /// Marks `hook` for `PassSplitter`, which needs only the hooks that name the picture.
    private mutating func mark(_ hook: Hook) {
        if hook.namesPicture { entries.append(.hook(hook)) }
    }

    private var lastStepIndex: Int? {
        entries.lastIndex { entry in
            if case .step = entry { true } else { false }
        }
    }

    private var lastHook: Hook? {
        for case .hook(let hook) in entries.reversed() {
            return hook
        }
        return nil
    }

    private mutating func bindNext(at hook: Hook, input: NodeSpec, space: NodeColorSpace?) -> NodeScheduler.BoundNode? {
        // Every hook asks, so a plan without nodes returns here.
        guard scheduler.pendingCount > 0 else { return nil }
        let (namespace, scoped) = (namespace, scoped)
        return scheduler.bindNext(at: hook, input: input, space: space) { name, scope in
            scoped.last { $0.scope == scope && $0.name == name }?.picture ?? namespace[name]
        }
    }

    /// Appends `node`, reading `input` (`nil`: the picture), writing the picture or `output`; a saving node writes its
    /// texture, which later nodes bind.
    private mutating func append(_ node: NodeScheduler.BoundNode, input: PictureRef?, output: DisplayTextureName? = nil) {
        for case .step(let index) in node.bindings + (input.map { [$0] } ?? []) {
            cuts.insert(index)
        }
        let step = LogicalStep(
            operation: .node(node.step),
            size: node.output.texture.size,
            format: node.output.texture.pixelFormat,
            transform: node.output.transform
        )
        let references = StepReferences(input: input, bindings: node.bindings, output: node.savedTexture ?? output, scratch: node.scratch)
        append(step, references: references.isEmpty ? nil : references)
        if let saved = node.savedTexture {
            let picture = Picture(ref: .step(entries.count - 1), spec: node.output)
            namespace[saved] = picture
            // A hook's name binds the hook's latest picture, which a saved texture must not shadow.
            if !Hook.allCases.contains(where: { $0.boundTexture == saved }) { scoped.append((node.scope, saved, picture)) }
        }
    }
}
