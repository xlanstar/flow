@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Who tone maps HDR (`render.tonemap`, docs/architecture/rendering.md#built-in-steps).
struct ToneMapTests {
    static let size = PixelSize(width: 1920, height: 1080)
    static let hdr = HDRMetadata(displayLuminance: 0.0001...4000, maxCLL: 1000)
    /// A compositor that tags PQ but cannot tone map it, nor show extended range.
    static let plain = OutputCapability(colorSpaces: OutputColorSpace.standard, pixelFormats: [.bgra8Unorm, .rgb10a2Unorm], toneMapsHDR: false)

    static func input(
        _ color: ColorInfo = DisplayGraphTests.pq,
        headroom: Double = 4,
        capability: OutputCapability = .compositor,
        adjustment: UserColorAdjustment = .neutral,
        toneMapper: ToneMapChoice
    ) -> DisplayGraphInput {
        DisplayGraphInput(
            source: StreamSpec(
                size: size,
                pixelFormat: .p010,
                color: color,
                hdr: hdr,
                geometry: .identity
            ),
            options: RenderOptions(adjustment: adjustment, toneMapper: toneMapper),
            outputSize: size,
            headroom: headroom,
            capability: capability
        )
    }

    static func compile(_ input: DisplayGraphInput, nodes: [any RenderNode] = []) throws -> DisplayGraph.Compiled {
        try DisplayGraph.compile(input, nodes: nodes.isEmpty ? nil : DisplayNodes(runtime: StubNode.runtime, nodes: nodes))
    }

    static func toneMap(_ plan: DisplayPlan) -> DisplayStep.ToneMap? {
        plan.passes.lazy.compactMap { $0.fused?.toneMap }.first
    }

    @Test("auto and system leave HDR to the compositor: the plan of a player without render.tonemap")
    func compositorByDefault() throws {
        let compositor = try Self.compile(Self.input(toneMapper: .auto))
        #expect(compositor.toneMapper == "system")
        #expect(try Self.compile(Self.input(toneMapper: .system)).plan == compositor.plan)
        #expect(compositor.plan.output.color.toneMapping == .compositor(Self.hdr))
        #expect(!compositor.plan.followsHeadroom)
        #expect(Self.toneMap(compositor.plan) == nil)
    }

    @Test("bt2390 on an EDR display: extended linear Display P3, to the current headroom")
    func graphToTheHeadroom() throws {
        let compiled = try Self.compile(Self.input(toneMapper: .bt2390))
        let plan = compiled.plan
        #expect(compiled.toneMapper == "bt2390")
        #expect(plan.output.pixelFormat == .rgba16Float)
        #expect(plan.output.color == OutputColor(primaries: .smpte432, transfer: .linear, dynamicRange: .extended))
        #expect(plan.followsHeadroom)
        #expect(plan.passes.count == 1)
        #expect(Self.toneMap(plan) == DisplayStep.ToneMap(sourcePeak: 1000, targetPeak: nil))
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb", "scale", "linearize", "toneMap", "encode"]])
        #expect(plan.passes[0].fused?.encode == .init(sourcePrimaries: .bt2020, primaries: .smpte432, curve: .linear))
        // Moving between EDR displays keeps the plan; the headroom is a per-frame value.
        #expect(try Self.compile(Self.input(headroom: 16, toneMapper: .bt2390)).plan == plan)
    }

    @Test("bt2390 on an SDR display maps to SDR white with the sRGB curve, in 10 bits")
    func graphToSDRWhite() throws {
        let plan = try Self.compile(Self.input(headroom: 1, toneMapper: .bt2390)).plan
        // The compositor tone maps nothing, so BGR order, which the display scans out directly.
        #expect(plan.output.pixelFormat == .bgr10a2Unorm)
        #expect(plan.output.color == OutputColor(primaries: .bt2020, transfer: .srgb))
        #expect(!plan.followsHeadroom)
        #expect(Self.toneMap(plan) == DisplayStep.ToneMap(sourcePeak: 1000, targetPeak: 203))
    }

    @Test("system falls back to the graph where the compositor cannot tone map")
    func systemFallsBackToTheGraph() throws {
        let compiled = try Self.compile(Self.input(capability: Self.plain, toneMapper: .system))
        #expect(compiled.toneMapper == "bt2390")
        #expect(compiled.plan.output.color == OutputColor(primaries: .bt2020, transfer: .srgb))
        #expect(try Self.compile(Self.input(capability: Self.plain, toneMapper: .auto)).plan == compiled.plan)
    }

    @Test("HLG tone maps from its 1000 cd/m² OOTF")
    func hlg() throws {
        let plan = try Self.compile(Self.input(DisplayGraphTests.hlg, toneMapper: .bt2390)).plan
        #expect(plan.passes.contains { $0.fused?.linearize == .init(transfer: .aribStdB67) })
        #expect(Self.toneMap(plan)?.sourcePeak == 1000)
    }

    @Test("Adjustments move the source peak the graph maps from")
    func adjustedPeak() throws {
        let brighter = UserColorAdjustment(brightness: 20)
        let plan = try Self.compile(Self.input(adjustment: brighter, toneMapper: .bt2390)).plan
        let operation = UserColorAdjustment(brightness: 20).operation(transfer: .smpte2084)
        #expect(Self.toneMap(plan)?.sourcePeak == min(operation.peak(after: 1000), 10_000))
    }

    @Test("A node's input and bindings are of the textures' formats, also where a built-in step wrote them after a node", arguments: [
        (Self.input(headroom: 1, toneMapper: .node("tonemap")), ["scaled", "tonemap", "output"]),
        (DisplayNodeTests.input(), ["main", "linear", "pre-kernel", "scale", "post-kernel", "scaled", "output"]),
    ])
    func specsAreThoseOfTheTextures(input: DisplayGraphInput, hooks: [String]) throws {
        let configured = Mutex([String: [TextureFormat]]())
        let nodes = Hook.allCases.filter { hooks.contains($0.description) }.map { hook in
            StubNode(hook.description, at: hook, bindings: hook > .main ? [.main] : []) { input, context in
                configured.withLock { $0[hook.description] = ([input] + context.bindings.values).map(\.texture.pixelFormat) }
                let size = hook == .scale ? context.scaledSize : input.texture.size
                return NodeSpec(texture: TextureSpec(size: size, pixelFormat: .rgba32Float))
            }
        }
        let plan = try Self.compile(input, nodes: nodes).plan
        #expect(DisplayNodeTests.nodeIDs(plan) == hooks)
        for case .node(let pass) in plan.passes {
            let formats = ([pass.input] + pass.bindings).map { plan.texture($0)?.pixelFormat }
            #expect(configured.withLock { $0[pass.node.id] } == formats, "\(pass.node.id) reads \(pass.input) and \(pass.bindings)")
        }
    }

    @Test("SDR has nothing to tone map whatever render.tonemap says")
    func sdr() throws {
        let compiled = try Self.compile(Self.input(.bt709, toneMapper: .bt2390))
        #expect(compiled.toneMapper == nil)
        #expect(try compiled.plan == DisplayGraph.compile(Self.input(.bt709, toneMapper: .auto)).plan)
    }

    @Test("A tonemap node replaces BT.2390 by id, or under auto where the graph tone maps; it learns the peaks")
    func nodes() throws {
        let context = Mutex<NodeContext?>(nil)
        let hable = StubNode("hable", at: .tonemap, colorSpace: .linearRGB) { input, given in
            context.withLock { $0 = given }
            return input
        }
        let chosen = try Self.compile(Self.input(toneMapper: .node("hable")), nodes: [hable])
        #expect(chosen.toneMapper == "hable")
        #expect(DisplayNodeTests.nodeIDs(chosen.plan) == ["hable"])
        #expect(Self.toneMap(chosen.plan) == nil)
        #expect(context.withLock { $0?.sourcePeak } == 1000)
        #expect(context.withLock { $0.map { $0.targetPeak == nil } } == true)

        // Missing: BT.2390.
        let missing = try Self.compile(Self.input(toneMapper: .node("reinhard")), nodes: [hable])
        #expect(missing.toneMapper == "bt2390")
        #expect(missing.skipped.map(\.reason) == ["render.tonemap is not hable"])

        // auto takes the compositor where it can, the node where the graph must.
        #expect(try Self.compile(Self.input(toneMapper: .auto), nodes: [hable]).toneMapper == "system")
        let auto = try Self.compile(Self.input(capability: Self.plain, toneMapper: .auto), nodes: [hable])
        #expect(auto.toneMapper == "hable")
        #expect(context.withLock { $0?.targetPeak } == 203)
        #expect(try Self.compile(Self.input(toneMapper: .bt2390), nodes: [hable]).toneMapper == "bt2390")
    }
}
