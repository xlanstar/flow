@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Testing

/// What nodes bind and save (docs/architecture/rendering.md#texture-table).
struct TextureNamespaceTests {
    static let edges = DisplayTextureName("EDGES")

    static func compile(_ nodes: [StubNode], input: DisplayGraphInput = DisplayNodeTests.input()) throws -> DisplayGraph.Compiled {
        try PlaneHookTests.compile(nodes, input: input)
    }

    @Test("Binding a hook's picture cuts the fused pass there, so it is written")
    func bindingCutsAtTheHook() throws {
        let compiled = try Self.compile([StubNode("binder", at: .scaled, bindings: [.main])])
        let plan = compiled.plan
        // The node ends the plan and writes the target itself.
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb"], ["scale"], ["binder"]])
        #expect(plan.textures.map(\.name) == [.main, .scaled])
        #expect(plan.passes[2] == .node(NodePass(node: .init(index: 0, id: "binder"), input: .scaled, output: .target, bindings: [.main])))
        #expect(plan.lifetime(of: .main) == 0...2)
        let minimalRead = try DisplayGraph.compile(DisplayNodeTests.input()).cost.bytesReadPerFrame
        #expect(compiled.cost.bytesReadPerFrame > minimalRead)
    }

    @Test("A binding nothing provides leaves the node out")
    func unresolvedBindingSkips() throws {
        let compiled = try Self.compile([
            StubNode("binder", at: .main, bindings: [DisplayTextureName("FOO")]),
            StubNode("later", at: .main, bindings: [.scaled]),
        ])
        #expect(try compiled.plan == DisplayGraph.compile(DisplayNodeTests.input()).plan)
        #expect(compiled.skipped.map(\.description) == [
            "binder: binds FOO, which is not available",
            "later: binds SCALED, which is not available",
        ])
    }

    @Test("A saved texture leaves the picture as it was; a later node binds it by name")
    func savedTextureBinds() throws {
        let saver = StubNode("saver", at: .main, savedTexture: Self.edges) { _, _ in
            NodeSpec(texture: TextureSpec(size: PixelSize(width: 64, height: 64), pixelFormat: .rgba16Float))
        }
        let binder = StubNode("binder", at: .scaled, bindings: [Self.edges]) { input, context in
            #expect(context.bindings[Self.edges]?.texture.size == PixelSize(width: 64, height: 64))
            return input
        }
        let plan = try Self.compile([saver, binder]).plan
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb"], ["saver"], ["scale"], ["binder"]])
        #expect(plan.textures.map(\.name) == [.main, Self.edges, .scaled])
        // The scale reads the picture before the saving node, not what it saved.
        #expect(plan.passes[2].input == .main)
        #expect(plan.passes[3].reads == [.scaled, Self.edges])
        #expect(plan.lifetime(of: Self.edges) == 1...3)
    }

    @Test("A node binds what its own instance or owner saved under a name, else what any node saved last")
    func savedTexturesResolveInScope() throws {
        func saver(_ id: String, _ size: Int) -> StubNode {
            StubNode(id, at: .main, savedTexture: Self.edges) { _, _ in
                NodeSpec(texture: TextureSpec(size: PixelSize(width: size, height: size), pixelFormat: .rgba16Float))
            }
        }
        func binder(_ id: String, expecting size: Int) -> StubNode {
            StubNode(id, at: .scaled, bindings: [Self.edges]) { input, context in
                guard context.bindings[Self.edges]?.texture.size.width == size else { throw StubNode.Failure() }
                return input
            }
        }
        func instance(_ entry: Int) -> DisplayNodes.Instance {
            DisplayNodes.Instance(entry: entry, type: "shader")
        }
        let compiled = try DisplayGraph.compile(DisplayNodeTests.input(), nodes: DisplayNodes(runtime: StubNode.runtime, offered: [
            DisplayNodes.Node(saver("module-saver", 16), owner: "module"),
            DisplayNodes.Node(binder("module-binder", expecting: 16), owner: "module"),
            DisplayNodes.Node(binder("other-binder", expecting: 64), owner: "other"),
            DisplayNodes.Node(saver("first-saver", 32), instance: instance(0)),
            DisplayNodes.Node(binder("first-binder", expecting: 32), instance: instance(0)),
            DisplayNodes.Node(saver("second-saver", 64), instance: instance(1)),
            DisplayNodes.Node(binder("second-binder", expecting: 64), instance: instance(1)),
            DisplayNodes.Node(binder("third-binder", expecting: 64), instance: instance(2)),
        ]))
        #expect(compiled.skipped.isEmpty, "\(compiled.skipped)")
        #expect(compiled.nodes.count == 8)
    }

    @Test("A node that does not read its input counts no read of it and ends its lifetime at the last pass that does")
    func nodeNotReadingItsInput() throws {
        let saver = StubNode("saver", at: .main, savedTexture: Self.edges)
        func compile(readsInput: Bool) throws -> DisplayGraph.Compiled {
            try Self.compile([saver, StubNode("conv", at: .main, readsInput: readsInput, bindings: [Self.edges])])
        }
        let compiled = try compile(readsInput: false)
        let plan = compiled.plan
        let main2 = DisplayTextureName("MAIN2")
        #expect(plan.textures.map(\.name) == [.main, Self.edges, main2])
        // The runtime still gets the picture at the hook as the node's input.
        let conv = NodePass(node: .init(index: 1, id: "conv", readsInput: false), input: .main, output: .texture(main2), bindings: [Self.edges])
        #expect(plan.passes[2] == .node(conv))
        #expect(plan.passes[2].reads == [Self.edges])
        #expect(!plan.passes[2].reads(.main))
        #expect(plan.lifetime(of: .main) == 0...1)

        let reading = try compile(readsInput: true)
        #expect(reading.plan.lifetime(of: .main) == 0...2)
        let main = try #require(plan.texture(.main)).size.area * 8
        #expect(compiled.cost.bytesReadPerFrame == reading.cost.bytesReadPerFrame - main)
        #expect(compiled.cost.textureBytesPeak == reading.cost.textureBytesPeak - main)
    }

    @Test("A saving node that ends the plan still leaves the picture to the target")
    func savedTextureAtTheEnd() throws {
        var input = DisplayNodeTests.input()
        input.options.dither = .no
        let plan = try Self.compile([StubNode("saver", at: .output, savedTexture: Self.edges)], input: input).plan
        let output2 = DisplayTextureName("OUTPUT2")
        #expect(plan.passes.map(\.output) == [.texture(output2), .texture(Self.edges), .target])
        #expect(plan.passes[2] == .fused(FusedPass(fetch: .texture(output2), output: .target)))
    }

    @Test("Decoded planes bind without a pass of their own; NATIVE and CHROMA_SCALED are merged for a binding")
    func planesBind() throws {
        let luma = try Self.compile([StubNode("binder", at: .main, bindings: [.luma, .chroma])]).plan
        #expect(luma.passes.count == 3)
        #expect(luma.passes[1].reads == [.main, .plane(0), .plane(1)])

        // NATIVE takes the chroma already at luma size.
        let native = try Self.compile([StubNode("binder", at: .main, bindings: [.native, .chromaScaled])]).plan
        #expect(DisplayNodeTests.operations(native) == [["chroma", "chromaPlane"], ["native"], ["rgb"], ["binder"], ["scale", "dither"]])
        #expect(native.passes[3].reads == [.main, .native, .chromaScaled])

        // Cb and Cr of three planes merge for a binding of CHROMA.
        let merged = try Self.compile([StubNode("binder", at: .main, bindings: [.chroma])], input: PlaneHookTests.input(.yuv420p)).plan
        #expect(DisplayNodeTests.operations(merged) == [["chromaPlane"], ["chroma", "rgb"], ["binder"], ["scale", "dither"]])
    }

    @Test("A hook's name binds its picture, not a texture a node at the hook before saved")
    func hookNameSkipsSavedTextures() throws {
        var input = DisplayNodeTests.input()
        input.options.dither = .no
        let saver = StubNode("saver", at: .scaled, savedTexture: Self.edges) { _, _ in
            NodeSpec(texture: TextureSpec(size: PixelSize(width: 64, height: 64), pixelFormat: .rgba16Float))
        }
        let binder = StubNode("binder", at: .overlay, bindings: [.output]) { input, context in
            #expect(context.bindings[.output]?.texture.size == DisplayNodeTests.output)
            return input
        }
        let plan = try Self.compile([saver, binder], input: input).plan
        guard case .node(let pass) = plan.passes.last else {
            Issue.record("\(plan.passes)")
            return
        }
        #expect(pass.bindings.count == 1)
        #expect(pass.bindings != [Self.edges])
        #expect(pass.bindings == [pass.input])
    }

    @Test("A texture saved under a decoded plane's name leaves its node out")
    func savingAsDecodedPlaneSkips() throws {
        let compiled = try Self.compile([StubNode("saver", at: .main, savedTexture: .plane(0))])
        #expect(try compiled.plan == DisplayGraph.compile(DisplayNodeTests.input()).plan)
        #expect(compiled.skipped.map(\.reason) == ["saves as decoded plane PLANE0"])
        #expect(DisplayTextureName("PLANE02").decodedPlane == nil)
        #expect(DisplayTextureName("PLANE2").decodedPlane == 2)
    }

    @Test("Samplers bind and save nothing; exclusive hooks save nothing")
    func samplersAndExclusiveHooksSaveNothing() throws {
        let compiled = try Self.compile([
            StubNode("sampler", at: .scaled, isSampler: true, bindings: [.main]),
            StubNode("scaler", at: .scale, savedTexture: Self.edges),
        ])
        #expect(compiled.skipped.map(\.reason) == ["saves at scale, which it replaces", "a sampler binds or saves no texture"])
    }
}
