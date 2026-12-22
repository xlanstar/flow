import FlowModuleABI
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Testing

/// `Shaders/Sample.metal` as `FlowMetalLibrary` compiles it for this target, copied as `Invert.metallib` to a directory
/// of the fixture's own: a test deletes it.
final class SampleResources {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var library: URL { directory.appending(path: "Invert.metallib") }

    init() throws {
        let library = try #require(Bundle.module.resourceURL).appending(path: "FlowModuleSDKTests.metallib")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: library, to: self.library)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
struct DisplayNodeTests {
    let resources: SampleResources
    let host: TestHost

    init() throws {
        resources = try SampleResources()
        host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
    }

    func node(_ name: String) throws -> TestDisplayNode {
        try #require(host.displayNode(name))
    }

    /// A shared `rgba16Float` texture of `pixels`, row by row, which a node may also write.
    func texture(width: Int, height: Int, _ pixels: [SIMD4<Float16>]) throws -> any MTLTexture {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: width * 8)
        return texture
    }

    func pixels(of texture: any MTLTexture) -> [SIMD4<Float16>] {
        var pixels = [SIMD4<Float16>](repeating: .zero, count: texture.width * texture.height)
        pixels.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            texture.getBytes(address, bytesPerRow: texture.width * 8, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return pixels
    }

    // MARK: Registration

    @Test func flowReadsTheDescriptors() throws {
        #expect(try node("invert").descriptor == NodeDescriptor(id: "com.example.sample.invert", hook: .main, isPointwise: true))
        #expect(try node("probe").descriptor == NodeDescriptor(
            id: "com.example.sample.probe", hook: .scaled, readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
            properties: ["com.example.strength"], bindings: ["MAIN", "NATIVE"], savedTexture: "PROBE"
        ))
        #expect(try node("broken").descriptor == NodeDescriptor(id: "com.example.sample.broken", hook: .main))
        #expect(try node("sampler").descriptor == NodeDescriptor(id: "com.example.sample.sampler", hook: .scaled))
        #expect(host.displayNodes.map(\.isSampler) == [false, false, true, false])
        #expect(host.logs.contains(TestHost.LogEntry(.info, "library \(resources.library.path(percentEncoded: false))")))
    }

    /// `.displayNode` and the runtime's: `.displayNodeMetal4`, or for a sampler `.displaySamplerMetal4`.
    @Test(arguments: [
        (Capability.displayNode, [String]()), (.displayNodeMetal4, ["sampler"]), (.displaySamplerMetal4, ["invert", "probe", "broken"]),
    ])
    func nodesNeedTheirCapabilities(_ capability: Capability, _ registered: [String]) throws {
        let host = try TestHost(SampleModule.self, capabilities: Capability.all.subtracting([capability]))
        try host.activate()
        #expect(host.displayNodes.map(\.id) == registered.map { "com.example.sample.\($0)" })
        #expect(host.logs.contains(TestHost.LogEntry(.info, "register_failure Flow lacks \(capability.rawValue)")))
        #expect(host.logs.filter { $0.message == "node_destroy" }.count == 4 - registered.count, "The SDK releases nodes Flow refused")
        host.retire()
        #expect(host.isDestroyed)
    }

    @Test func hooksFlowDoesNotRunAreRefused() {
        #expect(throws: ModuleError(.failed, "Flow runs no nodes at the hook of luma")) {
            try RawRegistry.register { PlaneScaledLumaNode(host: $0) }
        }
    }

    @Test func setQualityOnlyWithSeveralLevels() throws {
        try node("invert").setQuality(0)
        try node("probe").setQuality(1)
        #expect(host.logs.filter { $0.message.hasPrefix("probe_quality") } == [TestHost.LogEntry(.info, "probe_quality 1")])
        #expect(try RawRegistry.register { SampleInvertNode(host: $0) } == false)
        #expect(try RawRegistry.register(SampleProbeNode.init) == true)
    }

    // MARK: configure

    @Test func configureAsksForTheOutputAndScratchTextures() throws {
        let input = NodeSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .rgba32Float, offset: SIMD2(0, 0.125))
        let context = NodeContext(hook: .scaled, nativeSize: input.size, scaledSize: PixelSize(width: 1280, height: 720))
        let textures = try node("probe").configure(input: input, context: context)
        #expect(textures == NodeTextures(
            output: NodeSpec(size: PixelSize(width: 1280, height: 360), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5)),
            scratch: [
                ScratchTexture(size: PixelSize(width: 160, height: 90), format: .r16Float),
                ScratchTexture(size: PixelSize(width: 640, height: 360), format: .rgba32Float),
            ],
            state: textures.state
        ))
        #expect(textures.state != nil, "The module's state, as Flow holds it")
        for entry in ["probe_spec_width 640", "probe_spec_height 360", "probe_spec_offset_y 125"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, entry)), "\(entry)")
        }
    }

    @Test func resourcesComeFromTheHost() throws {
        let input = NodeSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .rgba32Float)
        let context = NodeContext(hook: .main, nativeSize: input.size, scaledSize: input.size)
        #expect(try node("invert").configure(input: input, context: context) == NodeTextures(output: input))

        let without = try TestHost(SampleModule.self)
        try without.activate()
        let invert = try #require(without.displayNodes.first)
        #expect(throws: ModuleError(.failed, "no Invert.metallib")) { try invert.configure(input: input, context: context) }
    }

    /// Every kind of value, as Flow writes the context and the SDK reads it.
    @Test func contextRoundTrips() throws {
        let context = NodeContext(
            hook: .planeScaled(.chroma),
            nativeSize: PixelSize(width: 1920, height: 1080),
            scaledSize: PixelSize(width: 3840, height: 2160),
            properties: [
                "null": .null, "bool": .bool(true), "int": .int(-3), "double": .double(0.5), "string": .string("s"),
                "array": .array([.int(1), .string("a")]), "object": .object(["width": .int(7), "height": .int(9)]),
            ],
            sourcePeak: 1000,
            bindings: ["MAIN": NodeSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .rg16Float, offset: SIMD2(0.5, -0.25))]
        )
        #expect(try NodeContext(json: context.abiJSON) == context)
        #expect(PropertyValue.int(2).double == 2)
    }

    /// As configure fills them and Flow reads them; more than Flow has room for fails, as with a Flow that has none.
    @Test(arguments: [2, 0]) func scratchTexturesRoundTrip(capacity: Int) throws {
        let textures = NodeTextures(
            output: NodeSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .rgba32Float),
            scratch: TextureFormat.allCases.prefix(2).map { ScratchTexture(size: PixelSize(width: 3, height: 1), format: $0) }
        )
        var output = FlowNodeSpec.empty()
        var scratch = [FlowScratchTexture](repeating: .empty(), count: capacity)
        try withUnsafeMutablePointer(to: &output) { output in
            try scratch.withUnsafeMutableBufferPointer { scratch in
                let pointers: [UnsafeMutablePointer<FlowScratchTexture>?] = scratch.indices.map { index in scratch.baseAddress.map { $0 + index } }
                try pointers.withUnsafeBufferPointer { pointers in
                    var flow = FlowNodeTextures.empty()
                    flow.output = output
                    flow.scratch = pointers.baseAddress
                    flow.scratch_capacity = UInt32(capacity)
                    guard capacity > 0 else {
                        #expect(throws: ModuleError(.failed, "2 scratch textures, Flow takes 0")) { try textures.write(to: &flow, passesState: true) }
                        return
                    }
                    try textures.write(to: &flow, passesState: true)
                    #expect(try NodeTextures(flow) == textures)
                }
            }
        }
        #expect(TextureFormat.allCases.allSatisfy { TextureFormat(abiCode: $0.abiCode) == $0 })
    }

    /// `state` goes to Flow retained only when both sides list `.displayNodeState`, and `state_release` lets go of it.
    @Test(arguments: [true, false]) func stateRoundTrips(passesState: Bool) throws {
        final class State: Sendable {}
        var state: State? = State()
        weak let released = state
        var output = FlowNodeSpec.empty()
        var flow = FlowNodeTextures.empty()
        try withUnsafeMutablePointer(to: &output) { output in
            flow.output = output
            try NodeTextures(output: NodeSpec(size: PixelSize(width: 1, height: 1), pixelFormat: .rgba32Float), state: state)
                .write(to: &flow, passesState: passesState)
        }
        state = nil
        guard passesState else {
            #expect(flow.state == nil && flow.state_release == nil && released == nil)
            return
        }
        let pointer = try #require(flow.state)
        #expect(released != nil && NodeStateBox.state(at: pointer) === released)
        flow.state_release?(nil, pointer)
        #expect(released == nil)
    }

    @Test func descriptorRoundTrips() throws {
        let descriptor = NodeDescriptor(
            id: "x", hook: .preKernel, isPointwise: true, readsInput: false, colorSpace: .linearRGB, qualityLevels: 3,
            properties: ["a"], bindings: ["MAIN", "STATS"], savedTexture: "STATS"
        )
        #expect(try NodeDescriptor(id: "x", json: descriptor.abiJSON()) == descriptor)
        // As Flow: `null` is not a missing key in a descriptor, only in a context.
        #expect(throws: ModuleError(.failed, "descriptor: savedTexture is not a string")) {
            try NodeDescriptor(id: "x", json: #"{"hook": "main", "savedTexture": null}"#)
        }
    }

    // MARK: GPU

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func invertRendersOnTheGPU() throws {
        let output = try node("invert").render(TestImage(width: 2, height: 1, pixels: [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)]))
        #expect(output == TestImage(width: 2, height: 1, pixels: [SIMD4(0.75, 0.5, 0, 1), SIMD4(1, 1, 1, 0)]))
        #expect(try node("invert").residencySet == nil)
    }

    /// The sampler's function, linked as Flow links it, subtracts the input from the white its `encode` writes.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func samplerRendersThroughItsLinkedFunction() throws {
        let output = try node("sampler").render(TestImage(width: 2, height: 1, pixels: [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)]))
        #expect(output == TestImage(width: 2, height: 1, pixels: [SIMD4(0.75, 0.5, 0, 1), SIMD4(1, 1, 1, 0)]))
        #expect(host.logs.filter { $0.message == "sampler_encode" }.count == 1)
    }

    /// Flow keys its pipelines by the node: `prepare` gives the same function each time, under the same name.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func samplerFunctionIsTheLibrarys() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        try node("sampler").prepare(device: device)
        try node("sampler").prepare(device: device)
        #expect(host.logs.filter { $0.message == "sampler_prepare" }.count == 2)
        try FileManager.default.removeItem(at: resources.library)
        let other = try TestHost(SampleModule.self)
        try other.activate()
        #expect(throws: ModuleError.self) { try other.displayNode("sampler")?.prepare(device: device) }
    }

    /// A sampler draws what its function returns for the uniforms its `encode` wrote; a function its library lacks fails.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func samplerDrawsItsUniforms() throws {
        let host = try TestHost(UniformSamplerModule.self, moduleID: "com.example.uniforms")
        try host.activate()
        let output = try #require(host.displayNode("uniforms")).render(TestImage(width: 2, height: 1))
        #expect(output == TestImage(width: 2, height: 1, pixels: [SIMD4(0.25, 0.5, 0.75, 1), SIMD4(0.25, 0.5, 0.75, 1)]))
        #expect(throws: ModuleError(.failed, "the library has no function missing")) {
            try host.displayNode("missing")?.render(TestImage(width: 2, height: 1))
        }
    }

    /// Metal's debug layer, which scripts/test.sh turns on, allocates in every call: run with `swift test`.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4 && ProcessInfo.processInfo.environment["MTL_DEBUG_LAYER"] == nil))
    func samplerEncodeAllocatesNothing() throws {
        let host = try TestHost(UniformSamplerModule.self, moduleID: "com.example.uniforms")
        try host.activate()
        #expect(try #require(host.displayNode("uniforms")).encodeAllocations(TestImage(width: 2, height: 2)) == 0)
    }

    /// Each of `descriptor.bindings` takes an image by name.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func renderingNeedsAnImageForEachBinding() throws {
        let image = TestImage(width: 4, height: 4)
        #expect(throws: ModuleError(.failed, "no image for binding NATIVE")) { try node("probe").encodeAllocations(image, bindings: ["MAIN": image]) }
        _ = try node("probe").encodeAllocations(image, bindings: ["MAIN": image, "NATIVE": image])
        #expect(host.logs.contains(TestHost.LogEntry(.info, "probe_bindings 2")))
    }

    /// A node that leaves its output unwritten fails `render`, as Flow requires it written.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func renderCatchesAnUnwrittenOutput() throws {
        let host = try TestHost(UniformsModule.self, moduleID: "com.example.uniforms")
        try host.activate()
        #expect(throws: ModuleError(.failed, "encode did not write all of pass.output")) {
            try host.displayNode("quiet")?.render(TestImage(width: 2, height: 2))
        }
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func kernelRefusesAnotherDevice() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let kernel = Metal4ComputeKernel(function: "flow_invert", textures: 2)
        #expect(throws: ModuleError(.failed, "no function nothing in the library")) {
            try Metal4ComputeKernel(function: "nothing").prepare(device: device, library: device.makeLibrary(URL: resources.library))
        }
        try kernel.prepare(device: device, library: device.makeLibrary(URL: resources.library))
        try kernel.prepare(device: device, library: { throw ModuleError(.failed, "made again") }())
        let other = OtherDevice()
        #expect(throws: ModuleError(.failed, "flow_invert was made for another device")) {
            try kernel.prepare(device: unsafeBitCast(other, to: (any MTLDevice).self), library: device.makeLibrary(URL: resources.library))
        }
    }

    /// Metal's debug layer, which scripts/test.sh turns on, allocates in every call: run with `swift test`.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4 && ProcessInfo.processInfo.environment["MTL_DEBUG_LAYER"] == nil))
    func kernelDispatchAllocatesNothing() throws {
        #expect(try node("invert").encodeAllocations(TestImage(width: 4, height: 4)) == 0)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func runUsesTheGivenOutput() throws {
        let input = try texture(width: 2, height: 1, [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)])
        let output = try texture(width: 2, height: 1, [.zero, .zero])
        let ran = try node("invert").run(
            input: Metal4NodeTexture(texture: input),
            textures: NodeTextures(output: NodeSpec(size: PixelSize(width: 2, height: 1), pixelFormat: .rgba16Float)),
            output: output
        )
        #expect(ran === output)
        #expect(pixels(of: output) == [SIMD4(0.75, 0.5, 0, 1), SIMD4(1, 1, 1, 0)])
    }

    /// The probe reads the scratch textures `run` makes and writes the frame info into the given uniforms.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func runPassesScratchTexturesAndUniforms() throws {
        let probe = try node("probe")
        let spec = NodeSpec(size: PixelSize(width: 4, height: 4), pixelFormat: .rgba16Float)
        let textures = try probe.configure(input: spec, context: NodeContext(hook: .scaled, nativeSize: spec.size, scaledSize: spec.size))
        let input = try texture(width: 4, height: 4, [SIMD4<Float16>](repeating: .zero, count: 16))
        let uniforms = try #require(input.device.makeBuffer(length: 256, options: .storageModeShared))
        var frameInfo = [UInt8](repeating: 0, count: Metal4NodePass.frameInfoLength)
        frameInfo[24] = 7
        _ = try probe.run(input: Metal4NodeTexture(texture: input), textures: textures, uniforms: uniforms, frameInfo: frameInfo)
        for entry in ["probe_scratch 2004", "probe_uniforms 256", "probe_frame 7", "probe_state 4"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, entry)), "\(entry)")
        }
        #expect(uniforms.contents().load(fromByteOffset: 24, as: UInt8.self) == 7)
        #expect(probe.residencySet != nil)
    }

    /// A pass reads the state of its own plan's configure, whatever configured since.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func passesReadTheirPlansState() throws {
        let probe = try node("probe")
        func configure(width: Int) throws -> NodeTextures {
            let spec = NodeSpec(size: PixelSize(width: width, height: 4), pixelFormat: .rgba16Float)
            return try probe.configure(input: spec, context: NodeContext(hook: .scaled, nativeSize: spec.size, scaledSize: spec.size))
        }
        let (first, _) = try (configure(width: 8), configure(width: 16))
        let input = try texture(width: 4, height: 4, [SIMD4<Float16>](repeating: .zero, count: 16))
        _ = try probe.run(input: Metal4NodeTexture(texture: input), textures: first)
        #expect(host.logs.last { $0.message.hasPrefix("probe_state") } == TestHost.LogEntry(.info, "probe_state 8"))
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func prepareFailureCarriesTheModulesError() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        #expect(throws: ModuleError(.failed, "broken on purpose")) { try node("broken").prepare(device: device) }
        try FileManager.default.removeItem(at: resources.library)
        #expect(throws: ModuleError.self) { try node("invert").prepare(device: device) }
    }

    /// A Flow older than the SDK passes a shorter FlowFrameInfo; the rest reads as zero.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func shorterFrameInfoIsZeroFilled() throws {
        var uniforms = [UInt8](repeating: 0xFF, count: 256)
        let frameInfo = [UInt8](1...24)
        try withPass(uniforms: &uniforms, frameInfo: frameInfo) { $0.storeFrameInfo() }
        #expect(Array(uniforms[0..<24]) == frameInfo)
        #expect(uniforms[24..<48].allSatisfy { $0 == 0 })
        #expect(uniforms[48...].allSatisfy { $0 == 0xFF })
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func storesUniformsAtTheirOffsets() throws {
        var uniforms = [UInt8](repeating: 0, count: 256)
        try withPass(uniforms: &uniforms, frameInfo: [UInt8](repeating: 1, count: 48)) { pass in
            pass.storeFrameInfo(at: 64)
            pass.storeUniform(Float(0.5), at: 112)
        }
        #expect(uniforms[0..<64].allSatisfy { $0 == 0 })
        #expect(uniforms[64..<112].allSatisfy { $0 == 1 })
        #expect(uniforms.withUnsafeBytes { $0.load(fromByteOffset: 112, as: Float.self) } == 0.5)
    }

    // MARK: Release

    /// As in Flow, a node released on another thread is destroyed on the main thread.
    @Test func nodesAreDestroyedOnTheMainThread() async throws {
        var node: TestDisplayNode? = try node("invert")
        host.retire()
        let released = Task.detached { [node] in withExtendedLifetime(node) {} }
        node = nil
        await released.value
        while !host.isDestroyed {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(host.logs.contains(TestHost.LogEntry(.info, "node_destroy")))
        #expect(!host.logs.contains(TestHost.LogEntry(.info, "node_destroy_off_main")))
    }
}

/// Calls `body` with a pass of a 1 × 1 texture whose uniforms are `uniforms` and whose frame info is `frameInfo`.
func withPass(uniforms: inout [UInt8], frameInfo: [UInt8], _ body: (Metal4NodePass) -> Void) throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let texture = try #require(device.makeTexture(descriptor: MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false
    )))
    frameInfo.withUnsafeBytes { frameInfo in
        uniforms.withUnsafeMutableBytes { uniforms in
            var flow = FlowMetal4NodePass.empty()
            flow.input = .passUnretained(texture)
            flow.output = .passUnretained(texture)
            flow.uniforms = uniforms.baseAddress
            flow.uniform_length = UInt32(uniforms.count)
            flow.frame_info = frameInfo.baseAddress
            flow.frame_info_length = UInt32(frameInfo.count)
            body(Metal4NodePass(flow))
        }
    }
}

/// Another device, as far as `registryID` tells: all `Metal4ComputeKernel.prepare` asks of a device it has a pipeline
/// for.
final class OtherDevice: NSObject {
    @objc var registryID: UInt64 { .max }
}

/// A registry that only records whether a node came with `set_quality`, then destroys it, as Flow would release it.
@MainActor
enum RawRegistry {
    private static var hadSetQuality: Bool?

    /// Registers the node `make` makes with a host that does nothing; whether it had `set_quality`, `nil` if the
    /// registry was not called.
    static func register(_ make: (ModuleHost) -> some Metal4ShaderNode) throws(ModuleError) -> Bool? {
        hadSetQuality = nil
        var flow = FlowComponentRegistry.empty()
        flow.register_display_node = { _, _, node, _ in
            guard let node else { return FLOW_ERROR_FAILED }
            let present = node.pointee.set_quality != nil
            MainActor.assumeIsolated { RawRegistry.hadSetQuality = present }
            node.pointee.destroy(node.pointee.ctx)
            return FLOW_OK
        }
        let host = UnsafeMutablePointer<FlowHost>.allocate(capacity: 1)
        defer { host.deallocate() }
        host.initialize(to: FlowHost.empty())
        let moduleHost = ModuleHost(borrowing: host)
        try ComponentRegistry(flow, host: moduleHost, uses: Capability.all).register(make(moduleHost))
        return hadSetQuality
    }
}

/// At a hook flow_module.h has no name for.
final class PlaneScaledLumaNode: Metal4ShaderNode {
    let descriptor = NodeDescriptor(id: "luma", hook: .planeScaled(.luma))

    init(host: ModuleHost) {}

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { NodeTextures(output: input) }
    func prepare(device: any MTLDevice) throws {}
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {}
}
