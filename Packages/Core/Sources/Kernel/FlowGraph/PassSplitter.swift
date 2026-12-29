import FlowMedia
import FlowModuleAPI

/// A picture a step reads by reference rather than as the picture before it: a plane, or a texture a node binds
/// (docs/architecture/rendering.md#texture-table).
enum PictureRef: Hashable {
    /// A decoded plane of the frame (`DisplayTextureName.plane(_:)`).
    case decoded(Int)
    /// What the step at this index of the step list wrote; its pass ends there.
    case step(Int)
}

/// What a fetch of planes reads.
enum PlaneRefs: Equatable {
    /// `FusedPass.SourcePlanes.separate`: `chroma` `nil` for the decoded chroma planes.
    case separate(luma: PictureRef, chroma: PictureRef?)
    /// `FusedPass.SourcePlanes.native`.
    case native(PictureRef)

    var refs: [PictureRef] {
        switch self {
        case .separate(let luma, let chroma): chroma.map { [luma, $0] } ?? [luma]
        case .native(let ref): [ref]
        }
    }

    /// Reads only the decoded planes.
    var isDecoded: Bool {
        if case .separate(.decoded, nil) = self { true } else { false }
    }
}

/// A Display Graph step before pass assignment.
struct LogicalStep: Equatable {
    enum Operation: Equatable {
        /// From the source's planes, or textures in their place (`StepReferences.planes`), to non-linear R'G'B': a fetch.
        case source(FusedPass.SourceSteps)
        /// Planes of `StepReferences.planes` merged without converting them: a fetch no other step joins.
        case planes(PlaneMerge.Output, chromaUpsample: DisplayStep.ChromaUpsample?)
        case linearize(DisplayStep.Linearization)
        case sigmoidize(DisplayStep.Sigmoid)
        /// Resample to `DisplayPlan.Geometry.destination`: hardware bilinear, or with a sampler node as its filter.
        case scale(sampler: DisplayStep.Node?)
        case unsigmoidize(DisplayStep.Sigmoid)
        case delinearize(DisplayStep.Linearization)
        case toneMap(DisplayStep.ToneMap)
        case encode(DisplayStep.Encoding)
        case overlay(DisplayStep.Overlay)
        case dither(DisplayStep.Dither)
        /// A module's node: alone in its pass, or a sampler (`isSampler`), the fetch of a pass the steps after it join.
        case node(DisplayStep.Node)
    }

    var operation: Operation
    /// Picture size after the step.
    var size: PixelSize
    /// Format of that texture.
    var format = DisplayGraph.intermediateFormat
    /// Offset of that texture's samples (`DisplayTexture.transform`).
    var transform = TextureTransform.identity

    /// A node that dispatches itself (`ShaderNode` but a sampler): alone in its pass.
    var isolated: Bool {
        if case .node(let node) = operation { !node.isSampler } else { false }
    }
}

extension LogicalStep.Operation {
    /// The built-in steps it runs; none for a node.
    var kinds: [DisplayStep.Kind] {
        switch self {
        case .source(let steps):
            (steps.chromaUpsample == nil ? [] : [.chromaUpsample]) + [.yuvToRGB] + (steps.colorAdjust == nil ? [] : [.colorAdjust])
        case .planes(_, let chromaUpsample): chromaUpsample == nil ? [] : [.chromaUpsample]
        case .linearize: [.linearize]
        case .sigmoidize: [.sigmoidize]
        case .scale: [.scale]
        case .unsigmoidize: [.unsigmoidize]
        case .delinearize: [.delinearize]
        case .toneMap: [.toneMap]
        case .encode: [.encode]
        case .overlay: [.overlay]
        case .dither: [.dither]
        case .node: []
        }
    }
}

/// What a step reads and writes apart from the picture; `StepBuilder` keeps them beside the steps, so steps without them
/// copy as they did. A class: a plan without nodes handles only `nil` references, which cost a pointer.
final class StepReferences {
    /// What a node reads; `nil` for the picture.
    let input: PictureRef?
    /// What a node binds (`NodePass.bindings`).
    let bindings: [PictureRef]
    /// What a `source` or `planes` fetch reads; `nil` for the decoded planes.
    let planes: PlaneRefs?
    /// The texture the pass that ends with the step writes apart from the picture, which stays as it was: a plane's,
    /// or one a node saves; `nil` writes the picture, named by the hook it reached.
    let output: DisplayTextureName?
    /// A node's `NodePass.scratch`.
    let scratch: [ScratchTexture]

    init(
        input: PictureRef? = nil,
        bindings: [PictureRef] = [],
        planes: PlaneRefs? = nil,
        output: DisplayTextureName? = nil,
        scratch: [ScratchTexture] = []
    ) {
        self.input = input
        self.bindings = bindings
        self.planes = planes
        self.output = output
        self.scratch = scratch
    }

    /// Refers to nothing: the step reads and writes the picture.
    var isEmpty: Bool {
        input == nil && bindings.isEmpty && planes == nil && output == nil && scratch.isEmpty
    }
}

/// An entry of the step list `StepBuilder` builds: a step, or a hook the picture reaches that names it
/// (`Hook.namesPicture`), which names the texture of a pass that ends after it (docs/architecture/rendering.md#texture-table).
enum StepEntry: Equatable {
    case step(LogicalStep)
    case hook(Hook)
}

/// The fields of `FusedPass` but `output`, in its order: where a step goes in a fused pass.
enum FusedField: Comparable, CaseIterable {
    case fetch
    case scale
    case linearize
    case sigmoidize
    case unsigmoidize
    case delinearize
    case toneMap
    case encode
    case overlay
    case dither
}

/// Assigns steps to passes (docs/architecture/rendering.md#pass-splitting): a step joins the fused pass before it when its
/// field is free and comes after every field set; a node runs alone.
enum PassSplitter {
    struct Layout {
        var passes: [DisplayPass] = []
        var textures: [DisplayTexture] = []
        /// The texture holding the picture.
        fileprivate var picture: DisplayTextureName?
        /// What the pass that ended with the step at each index wrote.
        fileprivate var written = [Int: DisplayTextureName]()
    }

    /// Each pass reads the picture the pass before it wrote, named by the last hook it reached, or what its first step
    /// refers to (`references`, by step index); `cuts`: indices of steps a pass must end with, as a later step refers
    /// to what they wrote.
    static func split(_ entries: [StepEntry], references: [Int: StepReferences] = .init(), cuts: Set<Int> = .init()) -> Layout {
        // Without nodes no step refers to others or is cut: a copy of the loop without the tables, which costs a plan
        // without nodes less.
        if references.isEmpty {
            split(entries, references: references, cuts: cuts, referring: false)
        } else {
            split(entries, references: references, cuts: cuts, referring: true)
        }
    }

    @inline(__always)
    private static func split(_ entries: [StepEntry], references: [Int: StepReferences], cuts: Set<Int>, referring: Bool) -> Layout {
        var layout = Layout()
        var current: PendingPass?
        var hook: Hook?
        var picture: DisplayTextureName?
        // The last step, and the texture its pass writes apart from the picture.
        var lastStep: Int?
        var lastOutput: DisplayTextureName?
        for index in entries.indices {
            switch entries[index] {
            case .hook(let reached):
                hook = reached
                if let name = reached.arrivingTexture { picture = name }
            case .step(let step):
                let refs = referring ? references[index] : nil
                let cut = referring && lastStep.map(cuts.contains) == true
                if cut || current?.take(step) != true {
                    if let pass = current, let lastStep { layout.end(pass, step: lastStep, writing: lastOutput, picture: picture) }
                    current = if let refs {
                        PendingPass(
                            starting: step,
                            input: refs.input.map(layout.name(of:)) ?? layout.picture,
                            planes: layout.planes(refs.planes),
                            bindings: refs.bindings.map(layout.name(of:)),
                            scratch: refs.scratch
                        )
                    } else {
                        PendingPass(starting: step, input: layout.picture)
                    }
                }
                picture = hook?.leavingTexture ?? picture
                lastStep = index
                if referring { lastOutput = refs?.output }
            }
        }
        guard let current, let lastStep else { return layout }
        guard lastOutput != nil, let picture = layout.picture else {
            layout.passes.append(current.pass(output: .target))
            return layout
        }
        // A node saving a texture nothing binds ends the plan: the picture still goes to the target.
        layout.end(current, step: lastStep, writing: lastOutput, picture: nil)
        layout.passes.append(.fused(FusedPass(fetch: .texture(picture), output: .target)))
        return layout
    }
}

extension PassSplitter.Layout {
    /// Appends `pending`, whose last step is at `step`, writing `output` apart from the picture, or else the picture,
    /// named `picture`, `nil` for a pass that ends before any hook.
    fileprivate mutating func end(_ pending: PendingPass, step: Int, writing output: DisplayTextureName?, picture: DisplayTextureName?) {
        let name: DisplayTextureName
        if let output {
            name = unique(output)
        } else {
            guard let picture else { preconditionFailure("A pass ends before any hook") }
            name = unique(picture)
            self.picture = name
        }
        written[step] = name
        textures.append(DisplayTexture(name: name, size: pending.size, pixelFormat: pending.format, transform: pending.transform))
        passes.append(pending.pass(output: .texture(name)))
    }

    /// The texture `ref` names.
    fileprivate func name(of ref: PictureRef) -> DisplayTextureName {
        switch ref {
        case .decoded(let plane): return .plane(plane)
        case .step(let index):
            guard let name = written[index] else { preconditionFailure("A pass ends with step \(index), which a later one reads") }
            return name
        }
    }

    fileprivate func planes(_ refs: PlaneRefs?) -> FusedPass.SourcePlanes? {
        switch refs {
        case nil: nil
        case .separate(let luma, let chroma): .separate(luma: name(of: luma), chroma: chroma.map(name(of:)))
        case .native(let ref): .native(name(of: ref))
        }
    }

    /// `name`, or `name` numbered from 2 when a pass before wrote it: the plan names each texture once, and never
    /// `output`, the name of the kept picture (`DisplayPlan.writesOutput`), or a decoded plane's.
    private func unique(_ name: DisplayTextureName) -> DisplayTextureName {
        var candidate = name
        var number = 2
        while candidate == .output || candidate.decodedPlane != nil || textures.contains(where: { $0.name == candidate }) {
            candidate = DisplayTextureName("\(name.rawValue)\(number)")
            number += 1
        }
        return candidate
    }
}

/// The pass being filled, and what it writes.
private struct PendingPass {
    private enum Body {
        /// The last field set.
        case fused(FusedPass, last: FusedField)
        case node(NodePass)
    }

    private var body: Body
    /// Of the picture after its last step.
    private(set) var size: PixelSize
    private(set) var format: TextureFormat
    private(set) var transform: TextureTransform

    /// A pass that starts with `step`, reading `input`, the picture or what a node reads, or for a fetch of planes
    /// `planes`, `nil` for the decoded ones; a node binds `bindings` and uses `scratch`.
    init(
        starting step: LogicalStep,
        input: DisplayTextureName?,
        planes: FusedPass.SourcePlanes? = nil,
        bindings: [DisplayTextureName] = [],
        scratch: [ScratchTexture] = []
    ) {
        size = step.size
        format = step.format
        transform = step.transform
        func texture() -> DisplayTextureName {
            guard let input else { preconditionFailure("Only fetches of planes read no texture") }
            return input
        }
        switch step.operation {
        case .source(let steps):
            let fetch: FusedPass.Fetch = if let planes { .sourceTextures(steps, planes: planes) } else { .source(steps) }
            body = .fused(FusedPass(fetch: fetch, output: .target), last: .fetch)
        case .planes(let output, let chromaUpsample):
            guard let planes else { preconditionFailure("A merge names its planes") }
            let merge = PlaneMerge(planes: planes, chromaUpsample: chromaUpsample, output: output)
            // As if its last field were set: no step joins a merge.
            body = .fused(FusedPass(fetch: .planes(merge), output: .target), last: .dither)
        case .node(let node) where !node.isSampler:
            body = .node(NodePass(node: node, input: texture(), output: .target, bindings: bindings, scratch: scratch))
        // A sampler decides the sampling, so a bilinear `scale` after it starts a pass.
        case .node(let node):
            body = .fused(FusedPass(fetch: .sampler(node: node, input: texture()), output: .target), last: .scale)
        case .scale(let sampler?):
            body = .fused(FusedPass(fetch: .sampler(node: sampler, input: texture()), scale: true, output: .target), last: .scale)
        default:
            body = .fused(FusedPass(fetch: .texture(texture()), output: .target), last: .fetch)
            guard take(step) else { preconditionFailure("A step joins a pass of its own") }
        }
    }

    /// Adds `step` if it joins this pass: a fused pass whose fields after the fetch leave its field free and set none
    /// after it.
    mutating func take(_ step: LogicalStep) -> Bool {
        guard case .fused(var pass, let last) = body, let field = step.field, field > last else { return false }
        switch step.operation {
        case .scale: pass.scale = true
        case .linearize(let value): pass.linearize = value
        case .sigmoidize(let value): pass.sigmoidize = value
        case .unsigmoidize(let value): pass.unsigmoidize = value
        case .delinearize(let value): pass.delinearize = value
        case .toneMap(let value): pass.toneMap = value
        case .encode(let value): pass.encode = value
        case .overlay(let value): pass.overlay = value
        case .dither(let value): pass.dither = value
        case .source, .planes, .node: return false
        }
        body = .fused(pass, last: field)
        size = step.size
        format = step.format
        transform = step.transform
        return true
    }

    func pass(output: PassOutput) -> DisplayPass {
        switch body {
        case .fused(var pass, _):
            pass.output = output
            return .fused(pass)
        case .node(var pass):
            pass.output = output
            return .node(pass)
        }
    }
}

extension LogicalStep {
    /// Its field in a fused pass; `nil` for a node alone in its pass. A fetch of planes or a sampler starts a pass.
    fileprivate var field: FusedField? {
        switch operation {
        case .source, .planes: .fetch
        case .scale(let sampler): sampler == nil ? .scale : .fetch
        case .linearize: .linearize
        case .sigmoidize: .sigmoidize
        case .unsigmoidize: .unsigmoidize
        case .delinearize: .delinearize
        case .toneMap: .toneMap
        case .encode: .encode
        case .overlay: .overlay
        case .dither: .dither
        case .node(let node): node.isSampler ? .fetch : nil
        }
    }
}

extension Hook {
    /// The texture holding the picture as it arrives at the hook (mpv's names); `nil` keeps the name it had: at
    /// `pre-kernel` and `scale` MAIN, LINEAR, or SIGMOID by the scaling light, at `post-kernel` SCALED, and at `dither`
    /// OVERLAY. The plane hooks name what they write apart from the picture.
    var arrivingTexture: DisplayTextureName? {
        switch self {
        case .plane, .planeScaled, .preKernel, .scale, .postKernel, .dither: nil
        case .native: .native
        case .main: .main
        case .linear: .linear
        case .sigmoid: .sigmoid
        case .scaled, .tonemap: .scaled
        case .output: .output
        case .overlay: .overlay
        }
    }

    /// The texture holding what a step at the hook writes: what the hook replaces outputs the picture of the hook after
    /// it; `nil` keeps the name the picture had.
    var leavingTexture: DisplayTextureName? {
        switch self {
        case .scale: .scaled
        case .tonemap: .output
        default: arrivingTexture
        }
    }

    /// `arrivingTexture` or `leavingTexture` names the picture; a step after another hook leaves the name it had, so
    /// only these need a `StepEntry`.
    var namesPicture: Bool {
        switch self {
        case .plane, .planeScaled, .preKernel, .postKernel, .dither: false
        case .native, .main, .linear, .sigmoid, .scale, .scaled, .tonemap, .output, .overlay: true
        }
    }

    /// The name later nodes bind its picture by (docs/architecture/rendering.md#texture-table); `nil` where none.
    var boundTexture: DisplayTextureName? {
        switch self {
        case .plane(.luma): .luma
        case .plane(.chroma): .chroma
        case .planeScaled(.chroma): .chromaScaled
        case .native: .native
        case .main: .main
        case .linear: .linear
        case .sigmoid: .sigmoid
        case .preKernel: .preKernel
        case .postKernel: .postKernel
        case .scaled: .scaled
        case .output: .output
        case .plane, .planeScaled, .scale, .tonemap, .overlay, .dither: nil
        }
    }
}
