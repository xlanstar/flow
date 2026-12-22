@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Nodes at `plane`, `plane-scaled`, and `native`, and the merges they need (docs/architecture/rendering.md#hook-points).
struct PlaneHookTests {
    static let source = DisplayNodeTests.source
    static let chroma = PixelSize(width: 960, height: 540)

    static func input(_ format: VideoPixelFormat = .nv12) -> DisplayGraphInput {
        var input = DisplayNodeTests.input()
        input.source.pixelFormat = format
        return input
    }

    static func compile(_ nodes: [StubNode], input: DisplayGraphInput = input()) throws -> DisplayGraph.Compiled {
        let compiled = try DisplayNodeTests.compile(nodes, input: input)
        let violations = PlanInvariants.violations(of: compiled.plan, nodes: compiled.nodes)
        #expect(violations.isEmpty, "\(violations)")
        return compiled
    }

    static let upsample = DisplayStep.ChromaUpsample(subsampling: .yuv420, location: .left)

    /// The source steps of the pass that converts the planes, and the textures it reads in their place.
    static func sourceSteps(_ plan: DisplayPlan) -> (steps: FusedPass.SourceSteps, planes: FusedPass.SourcePlanes?)? {
        for case .fused(let pass) in plan.passes {
            switch pass.fetch {
            case .source(let steps): return (steps, nil)
            case .sourceTextures(let steps, let planes): return (steps, planes)
            default: continue
            }
        }
        return nil
    }

    @Test("A luma node reads the decoded plane; chroma is upsampled to its output, and scale resamples the rest")
    func lumaNodeDoubles() throws {
        let compiled = try Self.compile([StubNode.resizing("doubler", at: .plane(.luma), factor: 2)])
        let plan = compiled.plan
        let doubled = PixelSize(width: 3840, height: 2160)
        #expect(plan.passes.count == 2)
        #expect(plan.passes[0] == .node(NodePass(node: .init(index: 0, id: "doubler"), input: .plane(0), output: .texture(.luma))))
        #expect(plan.textures.map(\.name) == [.luma])
        #expect(plan.textures.map(\.size) == [doubled])
        let (steps, planes) = try #require(Self.sourceSteps(plan))
        #expect(planes == .separate(luma: .luma, chroma: nil))
        #expect(steps.chromaUpsample == Self.upsample)
        #expect(DisplayNodeTests.operations(plan)[1] == ["chroma", "rgb", "scale", "dither"])
        // The decoded luma, the doubled one, and the decoded chroma.
        let lumaBytes = Self.source.area
        #expect(compiled.cost.bytesReadPerFrame == lumaBytes + doubled.area * 8 + Self.chroma.area * 2)
    }

    @Test("A chroma node reads the decoded chroma plane; one at luma size needs no upsampling")
    func chromaNode() throws {
        let kept = try Self.compile([StubNode("chroma", at: .plane(.chroma))]).plan
        #expect(kept.passes[0] == .node(NodePass(node: .init(index: 0, id: "chroma"), input: .plane(1), output: .texture(.chroma))))
        #expect(Self.sourceSteps(kept)?.planes == .separate(luma: .plane(0), chroma: .chroma))
        #expect(Self.sourceSteps(kept)?.steps.chromaUpsample == Self.upsample)
        // Chroma sits at the source's chroma location, as libplacebo places it: left is a quarter chroma texel off.
        #expect(kept.texture(.chroma)?.transform == TextureTransform(offset: SIMD2(-0.25 / 960, 0)))

        // As KrigBilateral: chroma at the size of the luma it binds.
        let krig = StubNode("krig", at: .plane(.chroma), bindings: [.luma]) { input, context in
            let luma = try #require(context.bindings[.luma])
            return NodeSpec(texture: TextureSpec(size: luma.texture.size, pixelFormat: input.texture.pixelFormat))
        }
        let plan = try Self.compile([StubNode.resizing("doubler", at: .plane(.luma), factor: 2), krig]).plan
        guard case .node(let pass) = plan.passes[1] else {
            Issue.record("\(plan.passes[1])")
            return
        }
        #expect(pass.input == .plane(1))
        #expect(pass.bindings == [.luma])
        #expect(plan.texture(.chroma)?.size == PixelSize(width: 3840, height: 2160))
        #expect(Self.sourceSteps(plan)?.planes == .separate(luma: .luma, chroma: .chroma))
        #expect(Self.sourceSteps(plan)?.steps.chromaUpsample == nil)
    }

    @Test("A plane's nodes and merges have only its channels, of which every texture costs memory and bandwidth")
    func planeFormats() throws {
        let nodes = [StubNode("luma", at: .plane(.luma)), StubNode("chroma", at: .planeScaled(.chroma), bindings: [.luma])]
        let compiled = try Self.compile(nodes)
        let scaled2 = DisplayTextureName("CHROMA_SCALED2")
        #expect(compiled.plan.textures.map(\.name) == [.luma, .chromaScaled, scaled2])
        #expect(compiled.plan.textures.map(\.pixelFormat) == [.r16Float, .rg16Float, .rg16Float])
        let (luma, chroma) = (Self.source.area * 2, Self.source.area * 4)
        #expect(compiled.cost.textureBytesPeak == luma + 2 * chroma)
        #expect(compiled.cost.bytesWrittenPerFrame == luma + 2 * chroma + DisplayNodeTests.output.area * 4)
        // The decoded luma and chroma, what the chroma node reads, and what the conversion reads.
        #expect(compiled.cost.bytesReadPerFrame == Self.source.area + Self.chroma.area * 2 + (luma + chroma) * 2)

        let merged = try Self.compile([StubNode("chroma", at: .plane(.chroma))], input: Self.input(.yuv420p)).plan
        #expect(merged.textures.map(\.pixelFormat) == [.rg16Float, .rg16Float])
        let native = try Self.compile([StubNode("deband", at: .native)]).plan
        #expect(native.textures.map(\.pixelFormat) == [.rgba16Float, .rgba16Float])
    }

    @Test("A format without every channel of the picture leaves the node out, unless it saves a texture", arguments: [
        (Hook.plane(.luma), [TextureFormat]()),
        (.plane(.chroma), [.r16Float, .r32Float]),
        (.planeScaled(.chroma), [.r16Float, .r32Float]),
        (.native, [.r16Float, .rg16Float, .r32Float, .rg32Float]),
        (.main, [.r16Float, .rg16Float, .r32Float, .rg32Float]),
        (.output, [.r16Float, .rg16Float, .r32Float, .rg32Float]),
    ])
    func formatsHoldThePicture(hook: Hook, refused: [TextureFormat]) throws {
        for format in TextureFormat.allCases {
            func node(savedTexture: DisplayTextureName? = nil) -> StubNode {
                StubNode("node", at: hook, savedTexture: savedTexture) { input, _ in
                    NodeSpec(texture: TextureSpec(size: input.texture.size, pixelFormat: format), transform: input.transform)
                }
            }
            let compiled = try Self.compile([node()])
            if refused.contains(format) {
                let channels = hook.plane == .chroma ? 2 : 3
                #expect(compiled.skipped.map(\.reason) == ["writes \(format), but the picture at \(hook) has \(channels) channels"])
                #expect(!compiled.plan.passes.contains { if case .node = $0 { true } else { false } })
            } else {
                #expect(compiled.skipped.isEmpty)
                #expect(compiled.nodes.count == 1)
            }
            let saved = try Self.compile([node(savedTexture: DisplayTextureName("STATISTICS"))])
            #expect(saved.skipped.isEmpty)
            #expect(saved.plan.texture(DisplayTextureName("STATISTICS"))?.pixelFormat == format)
        }
    }

    @Test("Nodes know NATIVE's size after the plane nodes before them, and a plane's channels, decoded or not")
    func contextAndInputs() throws {
        let doubled = PixelSize(width: 3840, height: 2160)
        func node(_ id: String, at hook: Hook, reads expected: TextureFormat, output: PixelSize) -> StubNode {
            StubNode(id, at: hook, bindings: hook == .plane(.luma) ? [] : [.luma]) { input, context in
                let isLuma = hook == .plane(.luma) || context.bindings[.luma]?.texture == TextureSpec(size: doubled, pixelFormat: .r16Float)
                let nativeSize = hook == .plane(.luma) ? Self.source : doubled
                guard context.nativeSize == nativeSize, input.texture.pixelFormat == expected, isLuma else { throw StubNode.Failure() }
                return NodeSpec(texture: TextureSpec(size: output, pixelFormat: expected))
            }
        }
        let compiled = try Self.compile([
            node("luma", at: .plane(.luma), reads: .r16Float, output: doubled),
            node("chroma", at: .plane(.chroma), reads: .rg16Float, output: Self.chroma),
            node("main", at: .main, reads: .rgba16Float, output: doubled),
        ])
        #expect(compiled.skipped.isEmpty)
    }

    /// As mpv's `NATIVE.w`, of which Anime4K after a luma doubler picks its downscaler.
    @Test("nativeSize is that of a bound NATIVE, without the merge it needs, after each node that resizes it", arguments: [
        ([], 1), ([Hook.plane(.luma)], 2), ([.plane(.luma), .plane(.luma)], 4), ([.native], 2), ([.plane(.luma), .native, .native], 8),
        ([.main], 1), ([.plane(.chroma)], 1),
    ])
    func nativeSize(doubling hooks: [Hook], factor: Int) throws {
        let configured = Mutex([PixelSize]())
        let doublers = hooks.map { hook in
            StubNode("doubler", at: hook) { input, context in
                configured.withLock { $0.append(context.nativeSize) }
                let size = PixelSize(width: input.texture.size.width * 2, height: input.texture.size.height * 2)
                return NodeSpec(texture: TextureSpec(size: size, pixelFormat: input.texture.pixelFormat))
            }
        }
        func reader(bindings: [DisplayTextureName]) -> StubNode {
            StubNode("reader", at: .main, bindings: bindings) { input, context in
                configured.withLock { $0 += [context.nativeSize] + context.bindings.values.map(\.texture.size) }
                return input
            }
        }
        let expected = PixelSize(width: Self.source.width * factor, height: Self.source.height * factor)
        let plan = try Self.compile(doublers + [reader(bindings: [])]).plan
        // Each node on the way sees what those before it left.
        let resizing = hooks.filter { $0 == .plane(.luma) || $0 == .native }.count
        let seen = hooks.indices.map { min($0, resizing) }.map { PixelSize(width: Self.source.width << $0, height: Self.source.height << $0) }
        #expect(configured.withLock(\.self) == seen + [expected])
        #expect(hooks.contains(.native) || plan.texture(.native) == nil)
        configured.withLock { $0 = [] }
        _ = try Self.compile(doublers + [reader(bindings: [.native])])
        #expect(configured.withLock(\.self) == seen + [expected, expected])
    }

    @Test("Cb and Cr in two planes merge into one texture, only for a chroma node or binding", arguments: [
        VideoPixelFormat.yuv420p, .yuv444p10,
    ])
    func triPlanarChromaMerges(format: VideoPixelFormat) throws {
        let plan = try Self.compile([StubNode("chroma", at: .plane(.chroma))], input: Self.input(format)).plan
        let subsampling = try #require(format.chromaSubsampling)
        let merge = PlaneMerge(planes: .separate(luma: .plane(0), chroma: nil), chromaUpsample: nil, output: .chroma)
        #expect(plan.passes[0] == .fused(FusedPass(fetch: .planes(merge), output: .texture(.chroma))))
        #expect(plan.texture(.chroma)?.size == subsampling.chromaSize(for: Self.source))
        let location = DisplayStep.ChromaUpsample(subsampling: subsampling, location: .left)
        #expect(plan.texture(.chroma)?.transform == location.transform(chromaSize: subsampling.chromaSize(for: Self.source)))
        let chroma2 = DisplayTextureName("CHROMA2")
        #expect(plan.passes[1] == .node(NodePass(node: .init(index: 0, id: "chroma"), input: .chroma, output: .texture(chroma2))))
        #expect(Self.sourceSteps(plan)?.planes == .separate(luma: .plane(0), chroma: chroma2))

        let minimal = try DisplayGraph.compile(Self.input(format)).plan
        #expect(try Self.compile([StubNode("luma", at: .plane(.luma)) { input, _ in input }], input: Self.input(format)).plan.passes.count == 2)
        #expect(try Self.compile([], input: Self.input(format)).plan == minimal)
    }

    @Test("A plane-scaled node reads chroma upsampled to luma size, which the conversion then reads as it is")
    func planeScaledChroma() throws {
        let plan = try Self.compile([StubNode("chroma", at: .planeScaled(.chroma))]).plan
        let merge = PlaneMerge(planes: .separate(luma: .plane(0), chroma: nil), chromaUpsample: Self.upsample, output: .chroma)
        #expect(plan.passes[0] == .fused(FusedPass(fetch: .planes(merge), output: .texture(.chromaScaled))))
        #expect(plan.texture(.chromaScaled)?.size == Self.source)
        let scaled2 = DisplayTextureName("CHROMA_SCALED2")
        #expect(plan.passes[1] == .node(NodePass(node: .init(index: 0, id: "chroma"), input: .chromaScaled, output: .texture(scaled2))))
        #expect(Self.sourceSteps(plan)?.planes == .separate(luma: .plane(0), chroma: scaled2))
        #expect(Self.sourceSteps(plan)?.steps.chromaUpsample == nil)

        // 4:4:4 in two planes: the decoded chroma is already one texture at luma size.
        let nv24 = try Self.compile([StubNode("chroma", at: .planeScaled(.chroma))], input: Self.input(.nv24)).plan
        #expect(nv24.passes[0] == .node(NodePass(node: .init(index: 0, id: "chroma"), input: .plane(1), output: .texture(.chromaScaled))))
    }

    @Test("A native node reads the planes merged at luma size; the conversion reads its output")
    func nativeNode() throws {
        let compiled = try Self.compile([StubNode("deband", at: .native, colorSpace: .yCbCr)])
        let plan = compiled.plan
        let merge = PlaneMerge(planes: .separate(luma: .plane(0), chroma: nil), chromaUpsample: Self.upsample, output: .native)
        #expect(plan.passes[0] == .fused(FusedPass(fetch: .planes(merge), output: .texture(.native))))
        let native2 = DisplayTextureName("NATIVE2")
        #expect(plan.passes[1] == .node(NodePass(node: .init(index: 0, id: "deband"), input: .native, output: .texture(native2))))
        let (steps, planes) = try #require(Self.sourceSteps(plan))
        #expect(planes == .native(native2))
        #expect(steps.chromaUpsample == nil)
        #expect(compiled.skipped.isEmpty)
    }

    @Test("Merges are made only for nodes that can bind them; samplers run from main on")
    func mergesOnlyForBindableNodes() throws {
        // render.scale is bilinear, so no scale node takes the hook.
        var input = Self.input()
        input.options.scaler = .bilinear
        let scaler = StubNode("scaler", at: .scale, bindings: [.native]) { input, context in
            NodeSpec(texture: TextureSpec(size: context.scaledSize, pixelFormat: input.texture.pixelFormat))
        }
        let compiled = try Self.compile([scaler, StubNode("sampler", at: .plane(.luma), isSampler: true)], input: input)
        #expect(try compiled.plan == DisplayGraph.compile(input).plan)
        #expect(compiled.skipped.map(\.reason) == ["a sampler runs from main on", "render.scale is not scaler"])
    }

    @Test("Planes the frame has not leave their nodes out with a reason")
    func missingPlanes() throws {
        let gray = try Self.compile([StubNode("chroma", at: .plane(.chroma)), StubNode("scaled", at: .planeScaled(.chroma))], input: Self.input(.gray))
        #expect(try gray.plan == DisplayGraph.compile(Self.input(.gray)).plan)
        #expect(gray.skipped.map(\.reason) == ["gray has no chroma plane", "gray has no chroma plane"])

        let compiled = try Self.compile([
            StubNode("alpha", at: .plane(.alpha)),
            StubNode("rgb", at: .plane(.rgb)),
            StubNode("luma", at: .planeScaled(.luma)),
            StubNode("rgb-light", at: .plane(.luma), colorSpace: .nonlinearRGB),
        ])
        #expect(try compiled.plan == DisplayGraph.compile(Self.input()).plan)
        #expect(compiled.skipped.map(\.reason) == [
            "needs nonlinearRGB at plane(luma)", "nv12 has no alpha plane", "nv12 has no rgb plane", "luma is at luma size",
        ])
    }

    @Test("R'G'B' in Y'CbCr planes (the identity matrix) leaves plane and native nodes out; main nodes still run")
    func identityMatrixHasNoPlanes() throws {
        var input = Self.input(.nv24)
        input.source.color.matrix = .identity
        let compiled = try Self.compile(
            [StubNode("luma", at: .plane(.luma)), StubNode("native", at: .native), StubNode("invert", at: .main)],
            input: input
        )
        #expect(compiled.skipped.map(\.reason) == ["nv24 holds R'G'B'", "nv24 holds R'G'B'"])
        #expect(compiled.nodes.map(\.descriptor.id) == ["invert"])
        #expect(Self.sourceSteps(compiled.plan)?.steps.yuvToRGB.matrix == .identity)
        #expect(Self.sourceSteps(compiled.plan)?.planes == nil)
    }
}
