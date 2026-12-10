import FlowModuleABI
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Testing

/// `Shaders/Sample.metal` as `FlowMetalLibrary` compiles it for this target, copied to a directory of the fixture's own:
/// a test deletes it.
final class SampleResources {
    static let library = "FlowModuleSDKTests.metallib"

    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    init() throws {
        let library = try #require(Bundle.module.resourceURL).appending(path: Self.library)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: library, to: directory.appending(path: Self.library))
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
        #expect(try node("double").descriptor == NodeDescriptor(
            id: "com.example.sample.double", hook: .main, qualityLevels: 2, properties: ["com.example.sample.double"]
        ))
    }

    @Test(arguments: [Capability.displayNode, .displayNodeMetal4])
    func nodesNeedBothCapabilities(_ capability: Capability) throws {
        let host = try TestHost(moduleID: sampleModuleID, entry: sampleEntry, capabilities: Capability.all.subtracting([capability]))
        try host.activate()
        #expect(host.displayNodes.isEmpty)
        #expect(host.logs.contains(TestHost.LogEntry(.error, "register invert -5 \(capability.rawValue) is not used by both Flow and the module")))
        #expect(host.logs.contains(TestHost.LogEntry(.info, "invert deinit on main true")), "The SDK releases a node Flow refused")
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
        try node("double").setQuality(1)
        #expect(host.logs.filter { $0.message.hasPrefix("double quality") } == [TestHost.LogEntry(.info, "double quality 1")])
        #expect(try RawRegistry.register(SampleInvertNode.init) == false)
        #expect(try RawRegistry.register(SampleDoubleNode.init) == true)
    }

    // MARK: configure

    @Test func configureFollowsTheContext() throws {
        let input = NodeSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .bgra8Unorm, offset: SIMD2(0.5, 0))
        let double = try node("double")
        let size = PixelSize(width: 1280, height: 720)
        #expect(try double.configure(input: input, context: NodeContext(hook: .main, scaledSize: size)) == NodeTextures(
            output: NodeSpec(size: size, pixelFormat: .rgba16Float, offset: SIMD2(0.5, 0)),
            scratch: [ScratchTexture(size: size, format: .rgba16Float)]
        ))
        #expect(throws: ModuleError(.failed, "no 2× upscale needed")) {
            try double.configure(input: input, context: NodeContext(hook: .main, scaledSize: PixelSize(width: 960, height: 540)))
        }
        let off = NodeContext(hook: .main, scaledSize: PixelSize(width: 1280, height: 720), properties: ["com.example.sample.double": .bool(false)])
        #expect(throws: ModuleError(.failed, "turned off")) { try double.configure(input: input, context: off) }
    }

    @Test func resourcesComeFromTheHost() throws {
        let input = NodeSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .bgra8Unorm)
        let context = NodeContext(hook: .main, scaledSize: input.size)
        #expect(try node("invert").configure(input: input, context: context) == NodeTextures(output: input))

        let without = try TestHost(moduleID: sampleModuleID, entry: sampleEntry)
        try without.activate()
        let invert = try #require(without.displayNodes.first)
        #expect(throws: ModuleError(.failed, "the bundle has no Contents/Resources")) { try invert.configure(input: input, context: context) }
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
        var frameInfo = [UInt8](repeating: 0, count: Metal4NodePass.frameInfoLength)
        frameInfo[24] = 7
        let output = try node("invert").run(
            input: Metal4NodeTexture(texture: input),
            textures: NodeTextures(output: NodeSpec(size: PixelSize(width: 2, height: 1), pixelFormat: .rgba16Float)),
            frameInfo: frameInfo
        )
        #expect(pixels(of: output) == [SIMD4(0.75, 0.5, 0, 7), SIMD4(1, 1, 1, 7)])
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func runUsesTheGivenOutputAndUniforms() throws {
        let input = try texture(width: 2, height: 1, [SIMD4(0.25, 0.5, 1, 1), SIMD4(0, 0, 0, 0)])
        let output = try texture(width: 2, height: 1, [.zero, .zero])
        let uniforms = try #require(output.device.makeBuffer(length: 256, options: .storageModeShared))
        var frameInfo = [UInt8](repeating: 0, count: Metal4NodePass.frameInfoLength)
        frameInfo[24] = 7
        let ran = try node("invert").run(
            input: Metal4NodeTexture(texture: input),
            textures: NodeTextures(output: NodeSpec(size: PixelSize(width: 2, height: 1), pixelFormat: .rgba16Float)),
            output: output,
            uniforms: uniforms,
            frameInfo: frameInfo
        )
        #expect(ran === output)
        #expect(pixels(of: output) == [SIMD4(0.75, 0.5, 0, 7), SIMD4(1, 1, 1, 7)])
        #expect(uniforms.contents().load(fromByteOffset: 24, as: UInt8.self) == 7)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func doubleRunsOnTheGPU() throws {
        let input = try texture(width: 2, height: 1, [SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1)])
        let double = try node("double")
        let spec = NodeSpec(size: PixelSize(width: 2, height: 1), pixelFormat: .rgba16Float)
        let textures = try double.configure(input: spec, context: NodeContext(hook: .main, scaledSize: PixelSize(width: 4, height: 2)))
        let pixels = try pixels(of: double.run(input: Metal4NodeTexture(texture: input), textures: textures))
        let red = SIMD4<Float16>(1, 0, 0, 1)
        let green = SIMD4<Float16>(0, 1, 0, 1)
        #expect(pixels == [red, red, green, green, red, red, green, green])
        #expect(double.residencySet != nil)
        #expect(try node("invert").residencySet == nil)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func prepareFailureCarriesTheModulesError() throws {
        try FileManager.default.removeItem(at: resources.directory.appending(path: SampleResources.library))
        let device = try #require(MTLCreateSystemDefaultDevice())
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
        #expect(host.logs.contains(TestHost.LogEntry(.info, "invert deinit on main true")))
        #expect(!host.logs.contains(TestHost.LogEntry(.info, "invert deinit on main false")))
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
