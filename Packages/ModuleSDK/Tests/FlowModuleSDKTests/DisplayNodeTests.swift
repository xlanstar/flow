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
        host = try TestHost(moduleID: sampleModuleID, entry: sampleEntry, resources: resources.directory)
        try host.activate()
    }

    func node(_ name: String) throws -> TestDisplayNode {
        try #require(host.displayNodes.first { $0.id == "com.example.sample.\(name)" })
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
        #expect(host.logs.contains(TestHost.LogEntry(.info, "library \(resources.library.path(percentEncoded: false))")))
    }

    @Test(arguments: [Capability.displayNode, .displayNodeMetal4])
    func nodesNeedBothCapabilities(_ capability: Capability) throws {
        let host = try TestHost(moduleID: sampleModuleID, entry: sampleEntry, capabilities: Capability.all.subtracting([capability]))
        try host.activate()
        #expect(host.displayNodes.isEmpty)
        #expect(host.logs.contains(TestHost.LogEntry(.info, "register_invert -5")))
        #expect(host.logs.contains(TestHost.LogEntry(.info, "register_failure \(capability.rawValue) is not used by both Flow and the module")))
        #expect(host.logs.filter { $0.message == "node_destroy" }.count == 3, "The SDK releases nodes Flow refused")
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
        #expect(try RawRegistry.register(SampleInvertNode.init) == false)
        #expect(try RawRegistry.register(SampleProbeNode.init) == true)
    }

    // MARK: configure

    @Test func configureAsksForTheOutputAndScratchTextures() throws {
        let input = NodeSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .bgra8Unorm, offset: SIMD2(0, 0.125))
        let context = NodeContext(hook: .scaled, scaledSize: PixelSize(width: 1280, height: 720))
        #expect(try node("probe").configure(input: input, context: context) == NodeTextures(
            output: NodeSpec(size: PixelSize(width: 1280, height: 360), pixelFormat: .rgba16Float, offset: SIMD2(0.25, -0.5)),
            scratch: [
                ScratchTexture(size: PixelSize(width: 160, height: 90), format: .r16Float),
                ScratchTexture(size: PixelSize(width: 640, height: 360), format: .rgba32Float),
            ]
        ))
        for entry in ["probe_spec_width 640", "probe_spec_height 360", "probe_spec_offset_y 125"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, entry)), "\(entry)")
        }
    }

    @Test func resourcesComeFromTheHost() throws {
        let input = NodeSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .bgra8Unorm)
        let context = NodeContext(hook: .main, scaledSize: input.size)
        #expect(try node("invert").configure(input: input, context: context) == NodeTextures(output: input))

        let without = try TestHost(moduleID: sampleModuleID, entry: sampleEntry)
        try without.activate()
        let invert = try #require(without.displayNodes.first)
        #expect(throws: ModuleError(.failed, "no Invert.metallib")) { try invert.configure(input: input, context: context) }
    }

    /// Every kind of value, as Flow writes the context and the SDK reads it.
    @Test func contextRoundTrips() throws {
        let context = NodeContext(
            hook: .planeScaled(.chroma),
            scaledSize: PixelSize(width: 3840, height: 2160),
            properties: [
                "null": .null, "bool": .bool(true), "int": .int(-3), "double": .double(0.5), "string": .string("s"),
                "array": .array([.int(1), .string("a")]), "object": .object(["width": .int(7), "height": .int(9)]),
            ],
            sourcePeak: 1000,
            bindings: ["MAIN": NodeSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .rgb10a2Unorm, offset: SIMD2(0.5, -0.25))]
        )
        #expect(try NodeContext(json: context.abiJSON) == context)
        #expect(PropertyValue.int(2).double == 2)
    }

    /// As configure fills them and Flow reads them; more than Flow has room for fails, as with a Flow that has none.
    @Test(arguments: [2, 0]) func scratchTexturesRoundTrip(capacity: Int) throws {
        let textures = NodeTextures(
            output: NodeSpec(size: PixelSize(width: 4, height: 2), pixelFormat: .bgra8Unorm),
            scratch: ScratchTexture.Format.allCases.prefix(2).map { ScratchTexture(size: PixelSize(width: 3, height: 1), format: $0) }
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
                        #expect(throws: ModuleError(.failed, "2 scratch textures, Flow takes 0")) { try textures.write(to: &flow) }
                        return
                    }
                    try textures.write(to: &flow)
                    #expect(try NodeTextures(flow) == textures)
                }
            }
        }
        #expect(ScratchTexture.Format.allCases.allSatisfy { ScratchTexture.Format(abiCode: $0.abiCode) == $0 })
    }

    @Test func descriptorRoundTrips() throws {
        let descriptor = NodeDescriptor(
            id: "x", hook: .preKernel, isPointwise: true, readsInput: false, colorSpace: .linearRGB, qualityLevels: 3,
            properties: ["a"], bindings: ["MAIN", "STATS"], savedTexture: "STATS"
        )
        #expect(try NodeDescriptor(id: "x", json: descriptor.abiJSON) == descriptor)
        // As Flow: `null` is not a missing key in a descriptor, only in a context.
        #expect(throws: ModuleError(.failed, "descriptor: savedTexture is not a string")) {
            try NodeDescriptor(id: "x", json: #"{"hook": "main", "savedTexture": null}"#)
        }
    }

    // MARK: GPU

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func invertRunsOnTheGPU() throws {
        let input = try texture(width: 2, height: 1, [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)])
        let output = try node("invert").run(
            input: Metal4NodeTexture(texture: input),
            textures: NodeTextures(output: NodeSpec(size: PixelSize(width: 2, height: 1), pixelFormat: .rgba16Float))
        )
        #expect(pixels(of: output) == [SIMD4(0.75, 0.5, 0, 1), SIMD4(1, 1, 1, 0)])
        #expect(try node("invert").residencySet == nil)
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
        let textures = try probe.configure(input: spec, context: NodeContext(hook: .scaled, scaledSize: spec.size))
        let input = try texture(width: 4, height: 4, [SIMD4<Float16>](repeating: .zero, count: 16))
        let uniforms = try #require(input.device.makeBuffer(length: 256, options: .storageModeShared))
        var frameInfo = [UInt8](repeating: 0, count: Metal4NodePass.frameInfoLength)
        frameInfo[24] = 7
        _ = try probe.run(input: Metal4NodeTexture(texture: input), textures: textures, uniforms: uniforms, frameInfo: frameInfo)
        for entry in ["probe_scratch 2004", "probe_uniforms 256", "probe_frame 7"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, entry)), "\(entry)")
        }
        #expect(uniforms.contents().load(fromByteOffset: 24, as: UInt8.self) == 7)
        #expect(probe.residencySet != nil)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func prepareFailureCarriesTheModulesError() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        #expect(throws: ModuleError(.failed, "broken on purpose")) { try node("broken").prepare(device: device) }
        try FileManager.default.removeItem(at: resources.library)
        #expect(throws: ModuleError.self) { try node("invert").prepare(device: device) }
    }

    /// A Flow older than the SDK passes a shorter FlowFrameInfo; the rest reads as zero.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func shorterFrameInfoIsZeroFilled() throws {
        let texture = try texture(width: 1, height: 1, [.zero])
        var uniforms = [UInt8](repeating: 0xFF, count: 256)
        let frameInfo = [UInt8](1...24)
        frameInfo.withUnsafeBytes { frameInfo in
            uniforms.withUnsafeMutableBytes { uniforms in
                var flow = FlowMetal4NodePass.empty()
                flow.input = .passUnretained(texture)
                flow.output = .passUnretained(texture)
                flow.uniforms = uniforms.baseAddress
                flow.frame_info = frameInfo.baseAddress
                flow.frame_info_length = UInt32(frameInfo.count)
                Metal4NodePass(flow).storeFrameInfo(at: uniforms.baseAddress.unsafelyUnwrapped)
            }
        }
        #expect(Array(uniforms[0..<24]) == frameInfo)
        #expect(uniforms[24..<48].allSatisfy { $0 == 0 })
        #expect(uniforms[48...].allSatisfy { $0 == 0xFF })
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
        try ComponentRegistry(flow, host: moduleHost).register(make(moduleHost))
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
