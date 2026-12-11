@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Testing

/// A node of `runtime` at `hook`; `output` derives its spec (default: unchanged), with `scratch` textures.
final class StubNode: ShaderNode {
    struct Failure: Error {}

    static let runtime = RuntimeID("stub")

    let descriptor: NodeDescriptor
    let runtime: RuntimeID
    private let output: @Sendable (NodeSpec, NodeContext) throws -> NodeSpec
    private let scratch: [ScratchTexture]

    convenience init(
        _ id: String,
        at hook: Hook,
        runtime: RuntimeID = StubNode.runtime,
        isPointwise: Bool = false,
        isSampler: Bool = false,
        readsInput: Bool = true,
        colorSpace: NodeColorSpace? = nil,
        properties: [String] = [],
        bindings: [DisplayTextureName] = [],
        savedTexture: DisplayTextureName? = nil,
        userOrder: Int? = nil,
        scratch: [ScratchTexture] = [],
        output: @escaping @Sendable (NodeSpec, NodeContext) throws -> NodeSpec = { input, _ in input }
    ) {
        self.init(
            id,
            placement: .display(hook),
            runtime: runtime,
            isPointwise: isPointwise,
            isSampler: isSampler,
            readsInput: readsInput,
            colorSpace: colorSpace,
            properties: properties,
            bindings: bindings,
            savedTexture: savedTexture,
            userOrder: userOrder,
            scratch: scratch,
            output: output
        )
    }

    init(
        _ id: String,
        placement: NodePlacement,
        runtime: RuntimeID = StubNode.runtime,
        isPointwise: Bool = false,
        isSampler: Bool = false,
        readsInput: Bool = true,
        colorSpace: NodeColorSpace? = nil,
        properties: [String] = [],
        bindings: [DisplayTextureName] = [],
        savedTexture: DisplayTextureName? = nil,
        userOrder: Int? = nil,
        scratch: [ScratchTexture] = [],
        output: @escaping @Sendable (NodeSpec, NodeContext) throws -> NodeSpec = { input, _ in input }
    ) {
        descriptor = NodeDescriptor(
            id: id,
            placement: placement,
            isPointwise: isPointwise,
            isSampler: isSampler,
            readsInput: readsInput,
            colorSpace: colorSpace,
            properties: properties,
            bindings: bindings,
            savedTexture: savedTexture,
            userOrder: userOrder
        )
        self.runtime = runtime
        self.output = output
        self.scratch = scratch
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        try NodeTextures(output: output(input, context), scratch: scratch)
    }

    func setQuality(_ level: Int) {}

    /// A node at `hook` writing `factor` times its input's size.
    static func resizing(_ id: String, at hook: Hook, factor: Int, bindings: [DisplayTextureName] = []) -> StubNode {
        StubNode(id, at: hook, bindings: bindings) { input, _ in
            let size = input.texture.size
            return NodeSpec(texture: TextureSpec(size: PixelSize(width: size.width * factor, height: size.height * factor), pixelFormat: .rgba16Float))
        }
    }

    /// A `scale` node: resamples to what the context asks.
    static func scaler(_ id: String = "scaler", isSampler: Bool = false) -> StubNode {
        StubNode(id, at: .scale, isSampler: isSampler) { input, context in
            NodeSpec(texture: TextureSpec(size: context.scaledSize, pixelFormat: input.texture.pixelFormat))
        }
    }

    /// A `scale` node the `scale` step runs as its filter.
    static func sampler(_ id: String = "sampler") -> StubNode {
        scaler(id, isSampler: true)
    }
}

/// Hook scheduling, binding, and multi-pass plans (docs/architecture/rendering.md#hook-points).
struct DisplayNodeTests {
    static let source = PixelSize(width: 1920, height: 1080)
    static let output = PixelSize(width: 1280, height: 720)

    static func input(rotation: Rotation = .none, overlay: Bool = false) -> DisplayGraphInput {
        DisplayGraphInput(
            source: StreamSpec(
                size: source,
                pixelFormat: .nv12,
                color: .bt709,
                geometry: FrameGeometry(rotation: rotation)
            ),
            outputSize: output,
            overlay: overlay
        )
    }

    static func compile(_ nodes: [any RenderNode], input: DisplayGraphInput = input()) throws -> DisplayGraph.Compiled {
        try DisplayGraph.compile(input, nodes: DisplayNodes(runtime: StubNode.runtime, nodes: nodes))
    }

    /// Node ids in plan order: node passes and samplers.
    static func nodeIDs(_ plan: DisplayPlan) -> [String] {
        plan.passes.compactMap { pass in
            switch pass {
            case .node(let pass): pass.node.id
            case .fused(let pass): if case .sampler(let node, _) = pass.fetch { node.id } else { nil }
            }
        }
    }

    @Test("Without nodes the plan is the Minimal one")
    func noNodesKeepsMinimal() throws {
        let minimal = try DisplayGraph.compile(Self.input())
        let offered = try Self.compile([])
        #expect(offered.plan == minimal.plan)
        #expect(offered.cost == minimal.cost)
        #expect(offered.nodes.isEmpty)
        #expect(offered.redrawCost == nil)
    }

    @Test("A node placed in the Frame Graph is left out")
    func frameNodeIsLeftOut() throws {
        let compiled = try Self.compile([StubNode("filter", placement: .frame), StubNode("invert", at: .main)])
        #expect(compiled.nodes.map(\.descriptor.id) == ["invert"])
        #expect(compiled.skipped.map(\.description) == ["filter: placed in the Frame Graph"])
    }

    @Test("A main node cuts the built-in pass before and after it")
    func mainNodeRunsInItsOwnPass() throws {
        let compiled = try Self.compile([StubNode("invert", at: .main)])
        let plan = compiled.plan
        // The node computes in half floats, so the last pass dithers to the 8-bit drawable.
        let main2 = DisplayTextureName("MAIN2")
        #expect(Self.operations(plan) == [["chroma", "rgb"], ["invert"], ["scale", "dither"]])
        #expect(plan.passes.map(\.input) == [nil, .main, main2])
        #expect(plan.passes.map(\.output) == [.texture(.main), .texture(main2), .target])
        #expect(plan.passes[1] == .node(NodePass(node: .init(index: 0, id: "invert"), input: .main, output: .texture(main2))))
        // The scale samples the node's output at output coordinates.
        #expect(plan.passes[2].fused == FusedPass(fetch: .texture(main2), scale: true, dither: .init(bitDepth: 8), output: .target))
        #expect(plan.textures.map(\.size) == [Self.source, Self.source])
        #expect(compiled.nodes.map(\.descriptor.id) == ["invert"])
        #expect(!plan.writesOutput)

        let texture = Self.source.area * 8
        #expect(compiled.cost == DisplayCost(
            passCount: 3,
            textureBytesPeak: 2 * texture,
            bytesReadPerFrame: Self.source.area * 3 / 2 + 2 * texture,
            bytesWrittenPerFrame: Self.output.area * 4 + 2 * texture
        ))
    }

    @Test("A node's scratch textures go to its pass, counted at their peak; empty ones and a sampler's leave it out")
    func scratchTextures() throws {
        let scratch = [
            ScratchTexture(size: Self.source, format: .r16Float),
            ScratchTexture(size: PixelSize(width: 960, height: 540), format: .rgba32Float),
        ]
        let compiled = try Self.compile([StubNode("cnn", at: .main, scratch: scratch)])
        let main2 = DisplayTextureName("MAIN2")
        #expect(compiled.plan.passes[1] == .node(NodePass(
            node: .init(index: 0, id: "cnn"),
            input: .main,
            output: .texture(main2),
            scratch: scratch
        )))
        let texture = Self.source.area * 8
        #expect(compiled.cost.textureBytesPeak == 2 * texture + Self.source.area * 2 + 960 * 540 * 16)

        let empty = [ScratchTexture(size: .zero, format: .r16Float)]
        let skipped = try Self.compile([
            StubNode("empty", at: .main, scratch: empty),
            StubNode("sampler", at: .main, isSampler: true, scratch: scratch),
        ]).skipped
        #expect(skipped.map(\.description) == [
            "empty: empty scratch texture",
            "sampler: a sampler has no scratch textures",
        ])
    }

    @Test("Nodes run in hook order, then in preference order")
    func ordersByHook() throws {
        let plan = try Self.compile([
            StubNode("sharpen", at: .scaled),
            StubNode("first", at: .main),
            StubNode("second", at: .main),
        ]).plan
        #expect(Self.nodeIDs(plan) == ["first", "second", "sharpen"])
        #expect(plan.passes.count == 5)
        // Each texture is named by its hook, numbered when written again.
        #expect(plan.textures.map(\.name.rawValue) == ["MAIN", "MAIN2", "MAIN3", "SCALED"])
        // MAIN and MAIN3 never live in the same pass, so they can share memory.
        #expect(plan.lifetime(of: .main) == 0...1)
        #expect(plan.lifetime(of: DisplayTextureName("MAIN3")) == 2...3)
    }

    @Test("At a hook modules' nodes run first, then the user's in their order")
    func ordersUserNodesAfterModules() throws {
        let plan = try Self.compile([
            StubNode("second", at: .main, userOrder: 1),
            StubNode("first", at: .main, userOrder: 0),
            StubNode("module", at: .main),
            StubNode("first-again", at: .main, userOrder: 0),
        ]).plan
        #expect(Self.nodeIDs(plan) == ["module", "first", "first-again", "second"])
    }

    @Test("At a hook instances run after the others, in list order, each with its arguments; bypassed or at an exclusive hook, left out")
    func ordersInstancesAfterTheOthers() throws {
        let instance = StubNode("instance", at: .main) { input, context in
            guard context.arguments == ["radius": .int(2)] else { throw StubNode.Failure() }
            return input
        }
        func offer(_ node: StubNode, _ entry: Int, bypass: Bool = false) -> DisplayNodes.Node {
            DisplayNodes.Node(node, instance: DisplayNodes.Instance(entry: entry, type: node.descriptor.id, arguments: ["radius": .int(2)], isBypassed: bypass))
        }
        let compiled = try DisplayGraph.compile(Self.input(), nodes: DisplayNodes(runtime: StubNode.runtime, offered: [
            offer(StubNode("later", at: .main), 3),
            offer(instance, 1),
            offer(StubNode("bypassed", at: .main), 2, bypass: true),
            offer(StubNode("scaler", at: .scale), 0),
            DisplayNodes.Node(StubNode("user", at: .main, userOrder: 0)),
            DisplayNodes.Node(StubNode("module", at: .main)),
        ]))
        #expect(Self.nodeIDs(compiled.plan) == ["module", "user", "instance", "later"])
        #expect(compiled.skipped.map(\.description) == ["bypassed: bypassed", "scaler: render.scale chooses the node at scale"])
    }

    @Test("Pre-kernel and post-kernel nodes wrap the scaler in its light; post-kernel at the output size")
    func kernelHooksWrapTheScaler() throws {
        let compiled = try Self.compile([
            StubNode("post", at: .postKernel, colorSpace: .linearRGB),
            StubNode.scaler(),
            StubNode("pre", at: .preKernel, colorSpace: .linearRGB),
            StubNode("binds", at: .postKernel, bindings: [.preKernel]),
        ])
        let plan = compiled.plan
        // Down in linear light.
        #expect(Self.operations(plan) == [
            ["chroma", "rgb", "linearize"], ["pre"], ["scaler"], ["scale"], ["post"], ["binds"], ["delinearize", "dither"],
        ])
        #expect(plan.textures.map(\.name.rawValue) == ["LINEAR", "LINEAR2", "SCALED", "SCALED2", "SCALED3", "SCALED4"])
        #expect(plan.textures.last?.size == Self.output)
        // PREKERNEL names the picture the scaler read.
        guard case .node(let binds) = plan.passes[5] else {
            Issue.record("\(plan.passes)")
            return
        }
        #expect(binds.bindings == [DisplayTextureName("LINEAR2")])

        // Without a scale node they still run, around bilinear; the last node writes the target.
        let bilinear = try Self.compile([StubNode("pre", at: .preKernel), StubNode("post", at: .postKernel)]).plan
        #expect(Self.operations(bilinear) == [["chroma", "rgb"], ["pre"], ["scale"], ["post"]])
    }

    @Test("An exclusive hook runs its first node that binds")
    func exclusiveHookTakesOneNode() throws {
        var input = Self.input()
        input.options.dither = .node("fruit")
        let compiled = try Self.compile([
            StubNode("broken", at: .dither) { _, _ in throw StubNode.Failure() },
            StubNode("fruit", at: .dither),
            StubNode("fruit", at: .dither),
        ], input: input)
        #expect(Self.nodeIDs(compiled.plan) == ["fruit"])
        #expect(compiled.skipped.map(\.reason) == ["render.dither is not broken", "dither is taken by fruit"])
        // Dither runs last and writes the target.
        #expect(compiled.plan.passes.last?.output == .target)
    }

    @Test(
        "A texture is named by the last hook its picture reached: a dither node reads OVERLAY",
        arguments: [
            ([any RenderNode](), false, ["OVERLAY"]),
            ([], true, ["OVERLAY"]),
            ([StubNode("grain", at: .output)], false, ["OUTPUT2", "OVERLAY"]),
            ([StubNode("sharpen", at: .scaled)], false, ["SCALED", "OVERLAY"]),
        ]
    )
    func ditherNodeReadsOverlay(nodes: [any RenderNode], overlay: Bool, textures: [String]) throws {
        var input = Self.input(overlay: overlay)
        input.options.dither = .node("fruit")
        let plan = try Self.compile(nodes + [StubNode("fruit", at: .dither)], input: input).plan
        #expect(plan.textures.map(\.name.rawValue) == textures)
        #expect(Self.nodeIDs(plan).last == "fruit")
    }

    @Test("Nodes that cannot bind are left out")
    func leavesOutUnboundNodes() throws {
        // In the source's light, where linear has no hook.
        var input = Self.input()
        input.options.scaleLight = .gamma
        let compiled = try Self.compile([
            StubNode("other", at: .main, runtime: RuntimeID("other")),
            StubNode("alpha", at: .plane(.alpha)),
            StubNode("linear", at: .linear),
            StubNode("tonemap", at: .tonemap),
            StubNode("needs-linear", at: .main, colorSpace: .linearRGB),
            StubNode("shrinks", at: .scaled) { input, _ in
                NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: input.texture.pixelFormat))
            },
            StubNode("blurs", at: .main, isPointwise: true) { input, _ in
                NodeSpec(texture: input.texture, transform: TextureTransform(offset: SIMD2(0.5, 0)))
            },
            StubNode("wrong-scale", at: .scale),
        ], input: input)
        #expect(Self.nodeIDs(compiled.plan).isEmpty)
        #expect(try compiled.plan == DisplayGraph.compile(Self.input()).plan)
        #expect(compiled.skipped.map(\.id) == [
            "other", "alpha", "needs-linear", "blurs", "linear", "wrong-scale", "shrinks", "tonemap",
        ])
        // The compositor tone maps: the graph has no tonemap hook.
        #expect(compiled.skipped.last?.reason == "tonemap is not available")
    }

    @Test("A scale node resamples to the destination in stored orientation; the scale step then rotates and places it")
    func scaleNodeReplacesBilinear() throws {
        let compiled = try Self.compile([StubNode.scaler()], input: Self.input(rotation: .clockwise90))
        let plan = compiled.plan
        // 1920×1080 rotated into 1280×720: 405×720 upright, 720×405 stored.
        let stored = PixelSize(width: 720, height: 405)
        #expect(plan.geometry.destination.width == 405)
        // Down in linear light (`render.scale-light` auto).
        #expect(plan.textures.map(\.name) == [.linear, .scaled])
        #expect(plan.textures.map(\.size) == [Self.source, stored])
        #expect(plan.passes.count == 3)
        #expect(plan.passes[2].fused?.scale == true, "The scale step places the node's output")
    }

    @Test("A sampler is the scale step's filter, which starts the pass the steps after it join")
    func samplerFusesTheScaleStep() throws {
        let compiled = try Self.compile([StubNode.sampler()], input: Self.input(rotation: .clockwise90))
        let plan = compiled.plan
        #expect(Self.operations(plan) == [["chroma", "rgb", "linearize"], ["sampler", "scale", "delinearize", "dither"]])
        #expect(plan.passes[1].fused?.fetch == .sampler(node: .init(index: 0, id: "sampler", isSampler: true), input: .linear))
        #expect(plan.textures.map(\.name) == [.linear])
        #expect(compiled.nodes.map(\.descriptor.id) == ["sampler"])

        // Gamma light: the scaler's output is no longer the source's code values, so it dithers.
        var gamma = Self.input()
        gamma.options.scaleLight = .gamma
        #expect(try Self.operations(Self.compile([StubNode.sampler()], input: gamma).plan) == [["chroma", "rgb"], ["sampler", "scale", "dither"]])
    }

    @Test("A sampler at another hook starts a pass, which the steps after it join")
    func samplerFetchesItsPass() throws {
        let sharpen = StubNode("sharpen", at: .scaled, isPointwise: true, isSampler: true)
        let plan = try Self.compile([sharpen, StubNode.sampler()]).plan
        #expect(Self.operations(plan) == [["chroma", "rgb", "linearize"], ["sampler", "scale"], ["sharpen", "delinearize", "dither"]])
        // 1:1 at its hook.
        #expect(plan.passes[2].fused?.fetch == .sampler(node: .init(index: 1, id: "sharpen", isSampler: true), input: .scaled))
        #expect(plan.passes[2].fused?.scale == false)
        #expect(plan.passes.map(\.input) == [nil, .linear, .scaled])

        // At scale nothing would compensate an offset.
        let offset = StubNode("offset", at: .scale, isSampler: true) { input, context in
            NodeSpec(texture: TextureSpec(size: context.scaledSize, pixelFormat: input.texture.pixelFormat), transform: TextureTransform(offset: SIMD2(0.1, 0)))
        }
        #expect(try Self.compile([offset]).skipped.map(\.reason) == ["sampler with an offset"])
    }

    @Test("render.scale-light: auto as mpv for SDR, gamma for PQ and HLG; sigmoid there is linear", arguments: [
        (ScaleLight.auto, PixelSize(width: 3840, height: 2160), TransferCharacteristics.bt709, ScaleLight.sigmoid),
        (.auto, PixelSize(width: 1280, height: 720), .bt709, .linear),
        // Wider but shorter (another aspect ratio): downscaling.
        (.auto, PixelSize(width: 2560, height: 720), .bt709, .linear),
        (.auto, PixelSize(width: 3840, height: 2160), .smpte2084, .gamma),
        (.auto, PixelSize(width: 1280, height: 720), .aribStdB67, .gamma),
        (.sigmoid, PixelSize(width: 1280, height: 720), .bt709, .sigmoid),
        (.sigmoid, PixelSize(width: 3840, height: 2160), .smpte2084, .linear),
        (.linear, PixelSize(width: 3840, height: 2160), .smpte2084, .linear),
        (.gamma, PixelSize(width: 3840, height: 2160), .bt709, .gamma),
    ])
    func scaleLight(setting: ScaleLight, to: PixelSize, transfer: TransferCharacteristics, expected: ScaleLight) {
        #expect(DisplayGraph.scaleLight(setting, from: Self.source, to: to, transfer: transfer) == expected)
    }

    /// The steps of `plan`'s passes by name, in their order; a node or sampler by its id.
    static func operations(_ plan: DisplayPlan) -> [[String]] {
        operations(plan.passes)
    }

    static func operations(_ passes: [DisplayPass]) -> [[String]] {
        passes.map { pass in
            guard case .fused(let pass) = pass else {
                if case .node(let pass) = pass { return [pass.node.id] }
                return []
            }
            var names: [String] = []
            switch pass.fetch {
            case .source(let steps), .sourceTextures(let steps, _):
                if steps.chromaUpsample != nil { names.append("chroma") }
                names.append("rgb")
                if steps.colorAdjust != nil { names.append("adjust") }
            case .planes(let merge):
                if merge.chromaUpsample != nil { names.append("chroma") }
                names.append(merge.output == .native ? "native" : "chromaPlane")
            case .texture: break
            case .sampler(let node, _): names.append(node.id)
            }
            let fields: [(String, Bool)] = [
                ("scale", pass.scale),
                ("linearize", pass.linearize != nil),
                ("sigmoidize", pass.sigmoidize != nil),
                ("unsigmoidize", pass.unsigmoidize != nil),
                ("delinearize", pass.delinearize != nil),
                ("toneMap", pass.toneMap != nil),
                ("encode", pass.encode != nil),
                ("overlay", pass.overlay != nil),
                ("dither", pass.dither != nil),
            ]
            return names + fields.filter(\.1).map(\.0)
        }
    }

    @Test("A scale node upscales SDR in sigmoid light, undone before scaled; nodes at linear and sigmoid run")
    func sigmoidUpscaling() throws {
        let input = DisplayGraphInput(
            source: StreamSpec(
                size: Self.source,
                pixelFormat: .nv12,
                color: .bt709,
                geometry: FrameGeometry()
            ),
            outputSize: PixelSize(width: 3840, height: 2160)
        )
        let compiled = try Self.compile([
            StubNode("sharpen", at: .scaled, colorSpace: .linearRGB),
            StubNode.scaler(),
            StubNode("linear", at: .linear, colorSpace: .linearRGB),
            StubNode("sigmoid", at: .sigmoid),
            StubNode("needs-gamma", at: .sigmoid, colorSpace: .nonlinearRGB),
        ], input: input)
        #expect(Self.operations(compiled.plan) == [
            ["chroma", "rgb", "linearize"], ["linear"], ["sigmoidize"], ["sigmoid"], ["scaler"],
            ["scale", "unsigmoidize"], ["sharpen"], ["delinearize", "dither"],
        ])
        #expect(compiled.plan.textures.map(\.name.rawValue) == ["LINEAR", "LINEAR2", "SIGMOID", "SIGMOID2", "SCALED", "SCALED2", "SCALED3"])
        #expect(compiled.skipped.map(\.id) == ["needs-gamma"])
    }

    @Test("Without a scale node, or at 1:1, the picture stays in the source's light and bilinear folds into the fetch")
    func bilinearKeepsGamma() throws {
        let minimal = try DisplayGraph.compile(Self.input())
        var linear = Self.input()
        linear.options.scaleLight = .linear
        #expect(try Self.compile([StubNode("linear", at: .linear)], input: linear).plan == minimal.plan)

        var same = Self.input()
        same.outputSize = Self.source
        let compiled = try Self.compile([StubNode.scaler()], input: same)
        #expect(try compiled.plan == DisplayGraph.compile(same).plan)
        #expect(compiled.skipped.map(\.reason) == ["nothing to scale"])
    }

    @Test("render.scale picks the scale node by id, or bilinear")
    func scalerChoice() throws {
        let nodes = [StubNode.scaler("lanczos"), StubNode.scaler("ewa-lanczos")]
        var input = Self.input()
        input.options.scaler = .node("ewa-lanczos")
        let picked = try Self.compile(nodes, input: input)
        #expect(Self.nodeIDs(picked.plan) == ["ewa-lanczos"])
        #expect(picked.skipped.map(\.reason) == ["render.scale is not lanczos"])

        input.options.scaler = .auto
        #expect(try Self.nodeIDs(Self.compile(nodes, input: input).plan) == ["lanczos"])

        input.options.scaler = .bilinear
        #expect(try Self.compile(nodes, input: input).plan == DisplayGraph.compile(Self.input()).plan)

        // A scaler no module offers: bilinear, in the source's light.
        input.options.scaler = .node("spline36")
        #expect(try Self.compile(nodes, input: input).plan == DisplayGraph.compile(Self.input()).plan)
        #expect(ScalerChoice("auto") == .auto && ScalerChoice("bilinear") == .bilinear && ScalerChoice("x") == .node("x"))
    }

    @Test("A scale node that fails to bind leaves bilinear in the chosen light, in a pass of its own")
    func failedScalerKeepsTheLight() throws {
        let broken = StubNode("broken", at: .scale) { _, _ in throw StubNode.Failure() }
        let compiled = try Self.compile([broken])
        #expect(Self.operations(compiled.plan) == [["chroma", "rgb", "linearize"], ["scale", "delinearize", "dither"]])
        #expect(compiled.plan.passes[1].fused?.fetch == .texture(.linear))
    }

    @Test("A node's offset reaches the texture the scale step reads")
    func transformReachesTheScaler() throws {
        let offset = SIMD2(0.25 / 1920, 0)
        let prescale = StubNode("prescale", at: .main) { _, _ in
            NodeSpec(texture: TextureSpec(size: PixelSize(width: 3840, height: 2160), pixelFormat: .rgba16Float), transform: TextureTransform(offset: offset))
        }
        let plan = try Self.compile([prescale]).plan
        #expect(plan.textures.last?.transform.offset == offset)
        #expect(plan.textures.last?.size == PixelSize(width: 3840, height: 2160))
    }

    @Test("A node configures with the values of the properties it reads, and only those")
    func nodesReadTheirProperties() throws {
        let sharpen = StubNode("sharpen", at: .scaled, properties: ["render.sharpen"]) { input, context in
            guard context.properties["render.sharpen"] == .double(0.5) else { throw StubNode.Failure() }
            return input
        }
        let other = StubNode("other", at: .main) { input, context in
            guard context.properties.isEmpty else { throw StubNode.Failure() }
            return input
        }
        let offered = DisplayNodes(
            runtime: StubNode.runtime,
            nodes: [sharpen, other],
            properties: ["render.sharpen": .double(0.5), "video.gamma": .int(0)]
        )
        #expect(DisplayNodes.propertyNames(of: offered.nodes.map(\.node)) == ["render.sharpen"])
        let compiled = try DisplayGraph.compile(Self.input(), nodes: offered)
        #expect(Self.nodeIDs(compiled.plan) == ["other", "sharpen"])
    }

    @Test("With overlays and more than one pass, the overlay pass also writes OUTPUT and redraws reuse it (ADR 25)")
    func overlayRedrawReusesOutput() throws {
        let compiled = try Self.compile([StubNode("invert", at: .main)], input: Self.input(overlay: true))
        let plan = compiled.plan
        #expect(plan.writesOutput)
        #expect(plan.passes.count == 3)
        let redraw = plan.redrawPasses
        #expect(redraw.count == 1)
        // Only the overlay and dither, from the kept OUTPUT.
        let last = try #require(plan.passes.last?.fused)
        #expect(Self.operations(plan).last == ["scale", "overlay", "dither"])
        #expect(redraw.first == .fused(FusedPass(fetch: .texture(.output), overlay: last.overlay, dither: last.dither, output: .target)))

        // rgb10a2Unorm: the overlay pass writes the bgra8Unorm drawable.
        let kept = Self.output.area * 4
        let target = Self.output.area * 4
        #expect(compiled.redrawCost == DisplayCost(passCount: 1, textureBytesPeak: 0, bytesReadPerFrame: kept, bytesWrittenPerFrame: target))
        #expect(compiled.cost.bytesWrittenPerFrame == target + 2 * Self.source.area * 8 + kept)
    }

    @Test(
        "OUTPUT is rgb10a2Unorm only for an 8-bit drawable its pass writes: 2 bits more for the dither",
        arguments: [
            (DisplayPixelFormat.bgra8Unorm, DisplayPixelFormat.rgb10a2Unorm),
            (.rgb10a2Unorm, .rgba16Float),
            (.rgba16Float, .rgba16Float),
        ]
    )
    func keptOutputFormat(drawable: DisplayPixelFormat, expected: DisplayPixelFormat) throws {
        var plan = try Self.compile([StubNode("invert", at: .main)], input: Self.input(overlay: true)).plan
        plan.output.pixelFormat = drawable
        #expect(plan.keptOutputFormat == expected)
    }

    @Test("Nodes after the overlay step redraw too; the plan never names a table texture OUTPUT")
    func nodesAfterOverlayJoinTheRedraw() throws {
        let plan = try Self.compile(
            [StubNode("grain", at: .output), StubNode("osd", at: .overlay), StubNode("dither", at: .dither)],
            input: Self.input(overlay: true)
        ).plan
        #expect(Self.nodeIDs(plan) == ["grain", "osd", "dither"])
        #expect(plan.textures.map(\.name.rawValue) == ["OUTPUT2", "OUTPUT3", "OVERLAY", "OVERLAY2"])
        #expect(plan.writesOutput)
        #expect(plan.keptOutputFormat == .rgba16Float, "The nodes after it read the picture unclamped")
        // Overlay blend, then the osd and dither passes.
        #expect(plan.redrawPasses.count == 3)
        #expect(plan.redrawPasses.map(\.output) == Array(plan.passes.suffix(3).map(\.output)))
    }
}
