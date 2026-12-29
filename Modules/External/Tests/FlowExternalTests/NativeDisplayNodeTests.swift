@testable import FlowExternal
@_spi(Benchmark) @testable import FlowMetal
@testable import FlowModuleConformance
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Metal
import Synchronization
import Testing

/// SyntheticNode.m's nodes through `NativeMetal4ShaderNode` and `NativeMetal4SamplerNode`, and the JSON of descriptors and
/// contexts.
@MainActor
struct NativeDisplayNodeTests {
    // MARK: JSON

    @Test func descriptorReadsEveryKey() throws {
        let descriptor = try NodeDescriptor(id: "x", json: """
        {"hook": "plane-scaled(chroma)", "isPointwise": true, "isSampler": true, "readsInput": false, "colorSpace": "yCbCr",
         "qualityLevels": 3, "properties": ["a", "b"], "bindings": ["MAIN", "LUMA"], "savedTexture": "FOO", "later": {}}
        """)
        #expect(descriptor == NodeDescriptor(
            id: "x", placement: .display(.planeScaled(.chroma)), isPointwise: true, isSampler: true, readsInput: false, colorSpace: .yCbCr,
            qualityLevels: 3, properties: ["a", "b"], bindings: [.main, DisplayTextureName("LUMA")],
            savedTexture: DisplayTextureName("FOO")
        ))
    }

    @Test func descriptorDefaultsAsNodeDescriptor() throws {
        #expect(try NodeDescriptor(id: "x", json: #"{"hook": "dither"}"#) == NodeDescriptor(id: "x", placement: .display(.dither)))
    }

    @Test(arguments: [
        ("[]", "descriptor: not a JSON object"),
        ("{", "descriptor: not a JSON object"),
        ("{}", "descriptor: no hook"),
        (#"{"hook": "nowhere"}"#, "descriptor: unknown hook nowhere"),
        (#"{"hook": "plane-scaled(luma)"}"#, "descriptor: unknown hook plane-scaled(luma)"),
        (#"{"hook": 1}"#, "descriptor: hook is not a string"),
        (#"{"hook": "main", "isPointwise": 1}"#, "descriptor: isPointwise is not a boolean"),
        (#"{"hook": "main", "qualityLevels": true}"#, "descriptor: qualityLevels is not an integer"),
        (#"{"hook": "main", "qualityLevels": 1.5}"#, "descriptor: qualityLevels is not an integer"),
        (#"{"hook": "main", "qualityLevels": 0}"#, "descriptor: qualityLevels below 1"),
        (#"{"hook": "main", "bindings": [1]}"#, "descriptor: bindings is not an array of strings"),
        (#"{"hook": "main", "colorSpace": "rgb"}"#, "descriptor: unknown colorSpace rgb"),
    ])
    func descriptorErrors(_ json: String, _ message: String) {
        #expect(throws: NativeModuleError.invalid(message)) { try NodeDescriptor(id: "x", json: json) }
    }

    /// flow_module.h names hooks as statistics do, and color spaces as Swift.
    @Test func namesAreTheSwiftOnes() {
        for (name, hook) in NativeDisplayNode.hooks {
            #expect(name == hook.description)
        }
        let planeScaled: [Hook] = [.planeScaled(.luma), .planeScaled(.rgb), .planeScaled(.xyz)]
        #expect(NativeDisplayNode.hooks.map(\.hook) == Hook.allCases.filter { !planeScaled.contains($0) })
        for (name, colorSpace) in NativeDisplayNode.colorSpaces {
            #expect(name == String(describing: colorSpace))
        }
        #expect(NativeDisplayNode.colorSpaces.count == 3)
    }

    @Test func contextIsTheMCPEncoding() throws {
        let spec = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .rg16Float),
            transform: TextureTransform(offset: SIMD2(0.5, -0.25))
        )
        let properties: [String: PropertyValue] = [
            "null": .null, "bool": .bool(true), "int": .int(-3), "double": .double(0.5), "time": .time(MediaTime(value: 3, timescale: 2)),
            "string": .string("s"), "size": .size(PixelSize(width: 7, height: 9)), "array": .array([.int(1), .string("a")]),
            "object": .object(["k": .bool(false)]),
        ]
        let context = NodeContext(
            hook: .postKernel,
            nativeSize: PixelSize(width: 640, height: 360),
            scaledSize: PixelSize(width: 1920, height: 1080),
            properties: properties,
            sourcePeak: 1000,
            bindings: [.main: spec],
            arguments: ["passes": .int(2)]
        )
        let json = try JSONSerialization.jsonObject(with: Data(context.abiJSON().utf8)) as? NSDictionary
        let expected: NSDictionary = [
            "hook": "post-kernel",
            "nativeSize": ["width": 640, "height": 360],
            "scaledSize": ["width": 1920, "height": 1080],
            "properties": properties.mapValues(\.jsonObject),
            "sourcePeak": 1000,
            "targetPeak": NSNull(),
            "arguments": ["passes": 2],
            "bindings": ["MAIN": ["width": 4, "height": 2, "pixelFormat": Int(FLOW_TEXTURE_FORMAT_RG16F), "offset": ["x": 0.5, "y": -0.25]]],
        ]
        #expect(json == expected)
        #expect((json?["properties"] as? NSDictionary)?["time"] as? Double == 1.5)
    }

    @Test func contextOutsideJSONFails() {
        let context = NodeContext(hook: .main, size: PixelSize(width: 1, height: 1), properties: ["x": .double(.nan)])
        #expect(throws: NativeModuleError.invalid("the node context is not valid JSON")) { try context.abiJSON() }
    }

    @Test(arguments: [(0, 1, FLOW_TEXTURE_FORMAT_R16F, "output size 0 × 1"), (1, 1, 9, "output pixel format 9")])
    func outputOutsideTheABIFails(_ width: Int32, _ height: Int32, _ format: Int32, _ message: String) {
        var spec = FlowNodeSpec.empty()
        spec.width = width
        spec.height = height
        spec.pixel_format = format
        #expect(throws: NativeModuleError.invalid(message)) { try NodeSpec(spec) }
    }

    // MARK: Registration

    @Test func registersEachNodeForItsRuntime() async throws {
        let (fixture, registrar) = try await Self.activate()
        #expect(registrar.renderNodes.map(\.descriptor.id) == ["invert", "probe", "sampler", "broken"].map { "com.example.synthetic.\($0)" })
        #expect(registrar.renderNodes.allSatisfy { node in
            (node is NativeMetal4SamplerNode) == node.descriptor.isSampler && node.runtime == Metal4DisplayRuntime.runtimeID
        })
        let sampler = try #require(registrar.node("com.example.synthetic.sampler") as? NativeMetal4SamplerNode)
        #expect(sampler.descriptor == NodeDescriptor(id: "com.example.synthetic.sampler", placement: .display(.scaled), isSampler: true))
        #expect(sampler.functionKey == "external/com.example.synthetic.sampler/")
        let invert = NodeDescriptor(id: "com.example.synthetic.invert", placement: .display(.main), isPointwise: true)
        #expect(registrar.node(invert.id).descriptor == invert)
        #expect(registrar.node("com.example.synthetic.probe").descriptor == NodeDescriptor(
            id: "com.example.synthetic.probe", placement: .display(.scaled), readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
            properties: ["com.example.strength"], bindings: [.main, DisplayTextureName("NATIVE")], savedTexture: DisplayTextureName("PROBE")
        ))
        for node in ["invert", "probe", "sampler", "broken"] {
            #expect(fixture.counter("register_\(node)") == Int64(FLOW_OK), "\(node)")
        }
        #expect(fixture.counter("register_unknown_runtime") == Int64(FLOW_ERROR_INCOMPATIBLE))
        #expect(fixture.counter("register_bad_descriptor") == Int64(FLOW_ERROR_FAILED))
        #expect(fixture.counter("node_destroy") == 0, "Flow leaves nodes it refused to the module")
    }

    /// `display.node` and the runtime's: `display.node.metal4`, or for a sampler `display.sampler.metal4`.
    @Test(arguments: [
        (FLOW_CAP_DISPLAY_NODE, [String]()), (FLOW_CAP_DISPLAY_NODE_METAL4, ["sampler"]), (FLOW_CAP_DISPLAY_SAMPLER_METAL4, ["invert", "probe", "broken"]),
    ])
    func nodesNeedTheirCapabilities(_ capability: String, _ registered: [String]) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle, capabilities: NativeHost.capabilities.subtracting([capability])).activate(registrar.context)
        #expect(registrar.renderNodes.map(\.descriptor.id) == registered.map { "com.example.synthetic.\($0)" })
        for node in ["invert", "sampler"] {
            let code = registered.contains(node) ? FLOW_OK : FLOW_ERROR_INCOMPATIBLE
            #expect(fixture.counter("register_\(node)") == Int64(code), "\(node)")
        }
        #expect(fixture.counter("node_destroy") == Int64(4 - registered.count), "The module lets go of nodes Flow refused")
    }

    @Test func registryIsRevokedAfterDeactivate() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        let registrar = RecordingComponentRegistrar()
        let module = NativeModule(bundle: fixture.bundle)
        try module.activate(registrar.context)
        #expect(fixture.registerNodeAgain() == FLOW_OK)
        module.deactivate()
        #expect(fixture.registerNodeAgain() == FLOW_ERROR_REVOKED)
        #expect(registrar.renderNodes.map(\.descriptor.id) == ["invert", "probe", "sampler", "broken", "late"].map { "com.example.synthetic.\($0)" })
    }

    @Test func resourcesAreTheBundles() async throws {
        let (fixture, registrar) = try await Self.activate()
        let library = fixture.bundle.url.appending(path: "Contents/Resources/Invert.metallib")
        #expect(fixture.text("library") == library.path(percentEncoded: false))
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float))
        let context = NodeContext(hook: .main, size: PixelSize(width: 2, height: 2))
        #expect(try registrar.node("com.example.synthetic.invert").configure(input: spec, context: context) == NodeTextures(output: spec))
        try FileManager.default.removeItem(at: library)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "no Invert.metallib")) {
            try registrar.node("com.example.synthetic.invert").configure(input: spec, context: context)
        }
    }

    @Test func resourcesFailWithoutThem() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        try FileManager.default.removeItem(at: fixture.bundle.url.appending(path: "Contents/Resources"))
        try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context)
        #expect(fixture.text("library").isEmpty)
    }

    // MARK: Calls

    @Test func configurePassesTheSpecAndContext() async throws {
        let (fixture, registrar) = try await Self.activate()
        let input = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .rg32Float),
            transform: TextureTransform(offset: SIMD2(0, 0.125))
        )
        let context = NodeContext(
            hook: .scaled, nativeSize: PixelSize(width: 640, height: 360), scaledSize: PixelSize(width: 1280, height: 720),
            properties: ["com.example.strength": .int(40)], bindings: [.main: input]
        )
        let textures = try registrar.node("com.example.synthetic.probe").configure(input: input, context: context)
        #expect(textures == NodeTextures(
            output: NodeSpec(
                texture: TextureSpec(size: PixelSize(width: 1280, height: 360), pixelFormat: .rgba16Float),
                transform: TextureTransform(offset: SIMD2(0.25, -0.5))
            ),
            scratch: [
                ScratchTexture(size: PixelSize(width: 160, height: 90), format: .r16Float),
                ScratchTexture(size: PixelSize(width: 640, height: 360), format: .rgba32Float),
            ],
            state: textures.state
        ))
        #expect(textures.state is NativeNodeState)
        #expect(fixture.counter("probe_spec_width") == 640)
        #expect(fixture.counter("probe_spec_height") == 360)
        #expect(fixture.counter("probe_spec_format") == Int64(FLOW_TEXTURE_FORMAT_RG32F))
        #expect(fixture.counter("probe_spec_offset_y") == 125)
        #expect(try fixture.text("probe_context") == (context.abiJSON()))
    }

    @Test func moreScratchTexturesThanRoomFail() async throws {
        let (_, registrar) = try await Self.activate()
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 33, height: 4), pixelFormat: .rgba16Float))
        let context = NodeContext(hook: .scaled, size: input.texture.size, bindings: [.main: input, .native: input])
        #expect(throws: NativeModuleError.invalid("33 scratch textures, room for 32")) {
            try registrar.node("com.example.synthetic.probe").configure(input: input, context: context)
        }
    }

    @Test func scratchTexturesNeedASizeAndAFormat() throws {
        func texture(_ width: Int32, _ height: Int32, _ format: Int32) -> FlowScratchTexture {
            var texture = FlowScratchTexture.empty()
            texture.width = width
            texture.height = height
            texture.format = format
            return texture
        }
        #expect(try ScratchTexture(texture(3, 2, FLOW_TEXTURE_FORMAT_RG32F)) == ScratchTexture(size: PixelSize(width: 3, height: 2), format: .rg32Float))
        #expect(throws: NativeModuleError.invalid("scratch size 0 × 2")) { try ScratchTexture(texture(0, 2, FLOW_TEXTURE_FORMAT_R16F)) }
        #expect(throws: NativeModuleError.invalid("scratch format 6")) { try ScratchTexture(texture(1, 1, 6)) }
        #expect(TextureFormat.allCases.map(\.abiCode) == Array(FLOW_TEXTURE_FORMAT_R16F...FLOW_TEXTURE_FORMAT_RGBA32F))
    }

    @Test func setQualityReachesTheNode() async throws {
        let (fixture, registrar) = try await Self.activate()
        registrar.node("com.example.synthetic.probe").setQuality(1)
        #expect(fixture.counter("probe_quality") == 1)
    }

    @Test(.requiresMetal4) func prepareMakesTheResidencySet() async throws {
        let (fixture, registrar) = try await Self.activate()
        let device = try #require(MTLCreateSystemDefaultDevice())
        let probe = try #require(registrar.node("com.example.synthetic.probe") as? any Metal4ShaderNode)
        try probe.prepare(device: device)
        #expect(probe.residencySet != nil)
        #expect(try #require(registrar.node("com.example.synthetic.invert") as? any Metal4ShaderNode).residencySet == nil)
        #expect(fixture.counter("probe_prepare") == 1)
    }

    /// A failed `prepare` is not tried again, and `configure` leaves the node out of later plans instead of failing them.
    @Test(.requiresMetal4) func prepareFailureLeavesTheNodeOut() async throws {
        let (fixture, registrar) = try await Self.activate()
        let device = try #require(MTLCreateSystemDefaultDevice())
        let broken = try #require(registrar.node("com.example.synthetic.broken") as? any Metal4ShaderNode)
        let failure = NativeModuleError.prepareFailed("broken on purpose (failed)")
        #expect(throws: failure) { try broken.prepare(device: device) }
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float))
        #expect(throws: failure) { try broken.configure(input: spec, context: NodeContext(hook: .main, size: spec.texture.size)) }
        #expect(throws: failure) { try broken.prepare(device: device) }
        #expect(fixture.counter("broken_prepare") == 1)
        #expect(failure.description == "prepare failed: broken on purpose (failed)")
    }

    /// The C module's `invert` and the built-in `InvertNode` run the same kernel: the same pass draws the same pixels.
    @Test(.requiresMetal4) func invertDrawsAsInvertNode() async throws {
        let (fixture, registrar) = try await Self.activate()
        let runner = try NodePassRunner()
        let input = try runner.texture(width: 7, height: 5) { x, y in SIMD4(Float(x) / 7, Float(y) / 5, 0.25, 0.75) }
        var drawn: [[SIMD4<Float>]] = []
        let nodes: [any Metal4ShaderNode] = try [#require(registrar.node("com.example.synthetic.invert") as? any Metal4ShaderNode), InvertNode()]
        for node in nodes {
            try node.prepare(device: runner.device)
            let output = try runner.texture(width: 7, height: 5)
            try runner.run(textures: [input, output]) { encoder in
                node.encode(encoder, pass: runner.pass(input: input, output: output))
            }
            drawn.append(runner.pixels(of: output))
        }
        #expect(drawn[0] == drawn[1])
        let inverted = SIMD4<Float>(6.0 / 7, 4.0 / 5, 0.75, 0.75)
        let error = drawn[0][8] - inverted
        #expect(max(error.max(), -error.min()) < 1e-6, "Pixel (1, 1)")
        #expect(fixture.counter("invert_encode") == 1)
    }

    /// Each configure's state goes to the passes of its plan, whatever configured since; once Flow lets go of it,
    /// `state_release` runs on the main thread.
    @Test(.requiresMetal4) func statesFollowTheirPlan() async throws {
        let (fixture, registrar) = try await Self.activate()
        let probe = try #require(registrar.node("com.example.synthetic.probe") as? any Metal4ShaderNode)
        func configure(width: Int) throws -> NodeTextures {
            let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: width, height: 4), pixelFormat: .rgba16Float))
            return try probe.configure(input: input, context: NodeContext(hook: .scaled, size: input.texture.size))
        }
        var first: NodeTextures? = try configure(width: 8)
        let second = try configure(width: 16)
        #expect(fixture.counter("probe_states") == 2)
        let runner = try NodePassRunner()
        let texture = try runner.texture(width: 1, height: 1)
        let encoder = try runner.begin(textures: [texture])
        for (textures, width) in [(first, 8), (second, 16), (nil, -1)] {
            probe.encode(encoder, pass: runner.pass(input: texture, output: texture, state: textures?.state))
            #expect(fixture.counter("probe_state") == Int64(width))
        }
        try runner.end(encoder, commits: false)

        first = nil
        #expect(fixture.counter("probe_states") == 2, "Released on the main thread, after this turn")
        while fixture.counter("probe_states") > 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.counter("probe_state_release_off_main") == 0)
        withExtendedLifetime(second) {}
    }

    // MARK: Release

    /// The Render thread may let go of a node last: its `destroy`, and the module's after it, still run on the main
    /// thread.
    @Test(.timeLimit(.minutes(1))) func nodesAreDestroyedOnTheMainThread() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        let module = NativeModule(bundle: fixture.bundle)
        var registrar: RecordingComponentRegistrar? = RecordingComponentRegistrar()
        try module.activate(#require(registrar).context)
        let nodes = try NodeHolder(#require(registrar).renderNodes)
        registrar = nil
        module.deactivate()
        LoadedImage.retire(fixture.bundle)
        #expect(fixture.counter("node_destroy") == 0)
        let releasedOffMain = await Task.detached { nodes.release() }.value
        #expect(releasedOffMain)
        while fixture.counter("node_destroy") < nodes.count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.counter("node_destroy_off_main") == 0)
        #expect(fixture.counter("probe_states") == 0 && fixture.counter("probe_states_at_destroy") == 0)
        #expect(fixture.counter("probe_state_release_off_main") == 0)
        #expect(fixture.counter("module_destroy") == 1)
        #expect(fixture.counter("used_after_destroy") == 0)
    }

    private static func activate() async throws -> (TestModule, RecordingComponentRegistrar) {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        return (fixture, registrar)
    }
}

// MARK: Samplers

extension NativeDisplayNodeTests {
    /// The C module's `sampler` links into a pass as Flow's runtime links one: it inverts with the white its `encode`
    /// writes into the uniforms.
    @Test(.requiresMetal4) func samplerDrawsThroughItsLinkedFunction() async throws {
        let (fixture, registrar) = try await Self.activate()
        let runner = try NodePassRunner()
        let sampler = try #require(registrar.node("com.example.synthetic.sampler") as? any Metal4SamplerNode)
        let function = try sampler.prepare(device: runner.device)
        #expect((function as? MTL4LibraryFunctionDescriptor)?.name == "flow_invert_sample")
        let pipeline = try runner.samplerPipeline(sampler)
        let input = try runner.texture(width: 7, height: 5) { x, y in SIMD4(Float(x) / 7, Float(y) / 5, 0.25, 0.75) }
        let output = try runner.texture(width: 7, height: 5)
        runner.encodeUniforms(sampler, state: nil)
        try runner.run(textures: [input, output]) { encoder in
            #expect(throws: Never.self) { try runner.dispatchSampler(pipeline, encoder, input: input, output: output) }
        }
        let error = runner.pixels(of: output)[8] - SIMD4<Float>(6.0 / 7, 4.0 / 5, 0.75, 0.75)
        #expect(max(error.max(), -error.min()) < 1e-6, "Pixel (1, 1)")
        #expect(fixture.counter("sampler_prepare") == 2)
        #expect(fixture.counter("sampler_encode") == 1)
    }

    /// What `prepare` gives must be a `[[visible]]` function of a library of the device; a failure is kept, as a shader
    /// node's, so `configure` leaves the node out of later plans.
    @Test(.requiresMetal4, arguments: [
        (false, "flow_invert_sample", "FlowMetal4SamplerFunction has no library or name"),
        (true, "", "FlowMetal4SamplerFunction has no library or name"),
        (true, "flow_invert_sample", "the library has no function flow_invert_sample"),
        (true, "hidden", "the library has no function hidden"),
    ])
    func samplerPrepareNeedsAFunction(_ hasLibrary: Bool, _ name: String, _ reason: String) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let source = "kernel void k() {}\nfloat4 hidden(float4 x) { return x; }"
        let stub = try SamplerStub(library: hasLibrary ? device.makeLibrary(source: source, options: nil) : nil, name: name)
        let node = try stub.node()
        let failure = NativeModuleError.prepareFailed("\(reason) (failed)")
        #expect(throws: failure) { try node.prepare(device: device) }
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float))
        #expect(throws: failure) { try node.configure(input: spec, context: NodeContext(hook: .scaled, size: spec.texture.size)) }
        #expect(throws: failure) { try node.prepare(device: device) }
        #expect(stub.prepares.load(ordering: .relaxed) == 1)
    }
}

extension RecordingComponentRegistrar {
    /// The registered `ShaderNode` with `id`.
    func node(_ id: String) -> any ShaderNode {
        // swiftlint:disable:next force_cast - The module registers only shader nodes.
        renderNodes.first { $0.descriptor.id == id } as! any ShaderNode
    }
}

/// A sampler made in Swift whose `prepare` gives `library` and `name`, counting its calls.
// @unchecked Sendable: immutable but `prepares`, an Atomic.
private final class SamplerStub: @unchecked Sendable {
    let library: (any MTLLibrary)?
    let name: String
    let prepares = Atomic(0)

    init(library: (any MTLLibrary)?, name: String) {
        self.library = library
        self.name = name
    }

    /// As `register_display_node` wraps it; holds this until the test ends.
    func node() throws -> NativeMetal4SamplerNode {
        var sampler = FlowMetal4Sampler.empty()
        sampler.prepare = { ctx, _, function, _ in
            // swiftlint:disable:next force_unwrapping - `node()` sets ctx.
            let stub = Unmanaged<SamplerStub>.fromOpaque(ctx!).takeUnretainedValue()
            stub.prepares.wrappingAdd(1, ordering: .relaxed)
            function?.pointee.library = stub.library.map { .passUnretained($0) }
            function?.pointee.name = FlowStr(data: strdup(stub.name), length: UInt64(stub.name.utf8.count))
            return FLOW_OK
        }
        let interface = UnsafeMutablePointer<FlowMetal4Sampler>.allocate(capacity: 1)
        interface.initialize(to: sampler)
        var node = FlowDisplayNode.empty()
        node.ctx = Unmanaged.passRetained(self).toOpaque()
        node.runtime = FlowStr(data: strdup(FLOW_RUNTIME_METAL4), length: UInt64(FLOW_RUNTIME_METAL4.utf8.count))
        node.configure = { _, _, _, _, _ in FLOW_OK }
        node.runtime_interface = UnsafeRawPointer(interface)
        let made = try withFlowStr(#"{"hook": "scaled", "isSampler": true}"#) { descriptor in
            node.descriptor = descriptor
            return try NativeDisplayNode.make(
                id: "com.example.stub.sampler", node: ModuleObject(node, lifetime: ModuleLifetime()),
                capabilities: DisplayNodeCapabilities(metal4Refusal: nil, samplerRefusal: nil, usesState: true), releases: MainThreadRelease()
            )
        }
        return try #require(made as? NativeMetal4SamplerNode)
    }
}

/// Holds nodes until `release()`, which another thread may call.
// @unchecked Sendable: `nodes` is written only by `release()`, which the test calls once.
final class NodeHolder: @unchecked Sendable {
    private var nodes: [any RenderNode]
    /// How many it was made with.
    let count: Int

    init(_ nodes: [any RenderNode]) {
        self.nodes = nodes
        count = nodes.count
    }

    /// Lets go of the nodes; whether this ran off the main thread.
    func release() -> Bool {
        nodes = []
        return !Thread.isMainThread
    }
}

extension NodeContext {
    /// A source of `size` that fills the output.
    init(hook: Hook, size: PixelSize, properties: [String: PropertyValue] = [:], bindings: [DisplayTextureName: NodeSpec] = [:]) {
        self.init(hook: hook, nativeSize: size, scaledSize: size, properties: properties, bindings: bindings)
    }
}
