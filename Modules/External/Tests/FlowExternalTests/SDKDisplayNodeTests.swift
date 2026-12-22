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
import Testing

/// The SDKs' example nodes (SDKNodes.swift's, SDK/rust/example's) through their bridges, `NativeMetal4ShaderNode`, and
/// `NativeMetal4SamplerNode`.
@MainActor
struct SDKDisplayNodeTests {
    @Test(arguments: SDKExample.available) func flowReadsTheDescriptors(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let id = example.moduleID
        #expect(try module.node("invert").descriptor == NodeDescriptor(id: "\(id).invert", placement: .display(.main), isPointwise: true))
        #expect(try module.node("broken").descriptor == NodeDescriptor(id: "\(id).broken", placement: .display(.main)))
        #expect(try module.sampler().descriptor == NodeDescriptor(id: "\(id).sampler", placement: .display(.scaled), isSampler: true))
        #expect(try module.node("probe").descriptor == NodeDescriptor(
            id: "\(id).probe", placement: .display(.scaled), readsInput: false, colorSpace: .linearRGB, qualityLevels: 2,
            properties: ["com.example.strength"], bindings: [.main, DisplayTextureName("NATIVE")], savedTexture: DisplayTextureName("PROBE")
        ))
    }

    @Test(arguments: SDKExample.available) func configureReadsFlowsSpecAndContext(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let input = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 640, height: 360), pixelFormat: .rg32Float),
            transform: TextureTransform(offset: SIMD2(0, 0.125))
        )
        let main = NodeSpec(
            texture: TextureSpec(size: PixelSize(width: 320, height: 180), pixelFormat: .rg16Float),
            transform: TextureTransform(offset: SIMD2(0.5, -0.25))
        )
        // Every kind of value, as Flow encodes it; configure gets them all, the scheduler's filter aside.
        let context = NodeContext(
            hook: .scaled,
            sourceSize: PixelSize(width: 1920, height: 1080),
            scaledSize: PixelSize(width: 1280, height: 720),
            properties: [
                "com.example.strength": .int(40), "double": .double(0.5), "whole": .double(2), "bool": .bool(true),
                "string": .string("s"), "null": .null, "time": .time(MediaTime(value: 3, timescale: 2)),
                "size": .size(PixelSize(width: 7, height: 9)), "array": .array([.int(1), .string("a")]),
            ],
            sourcePeak: 1000,
            targetPeak: 203.5,
            bindings: [.main: main]
        )
        #expect(try module.node("probe").configure(input: input, context: context) == NodeTextures(
            output: NodeSpec(
                texture: TextureSpec(size: PixelSize(width: 1280, height: 360), pixelFormat: .rgba16Float),
                transform: TextureTransform(offset: SIMD2(0.25, -0.5))
            ),
            scratch: [
                ScratchTexture(size: PixelSize(width: 160, height: 90), format: .r16Float),
                ScratchTexture(size: PixelSize(width: 640, height: 360), format: .rgba32Float),
            ]
        ))
        #expect(module.fixture.text("probe_context") == [
            "input 640x360 rg32Float 0.0,0.125", "hook scaled source 1920x1080 scaled 1280x720",
            #"properties array=[int(1),string("a")] bool=bool(true) com.example.strength=int(40) double=double(0.5) "#
                + #"null=null size={height:int(9),width:int(7)} string=string("s") time=double(1.5) whole=int(2)"#,
            "peaks 1000.0 203.5", "MAIN 320x180 rg16Float 0.5,-0.25",
        ].joined(separator: "; "))
        let recorded: [(String, Int64)] = [
            ("probe_configure", 1), ("probe_spec_width", 640), ("probe_spec_height", 360),
            ("probe_spec_format", Int64(FLOW_TEXTURE_FORMAT_RG32F)), ("probe_spec_offset_y", 125),
        ]
        for (name, value) in recorded {
            #expect(module.fixture.counter(name) == value, "\(name)")
        }
    }

    @Test(arguments: SDKExample.available) func setQualityReachesTheNode(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        try module.node("probe").setQuality(1)
        #expect(module.fixture.counter("probe_quality") == 1)
    }

    @Test(arguments: SDKExample.available) func resourcesAreTheBundles(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let library = module.fixture.bundle.url.appending(path: "Contents/Resources/Invert.metallib")
        #expect(module.fixture.text("library") == library.path(percentEncoded: false))
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float))
        let context = NodeContext(hook: .main, size: spec.texture.size)
        #expect(try module.node("invert").configure(input: spec, context: context) == NodeTextures(output: spec))
        try FileManager.default.removeItem(at: library)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "no Invert.metallib")) {
            try module.node("invert").configure(input: spec, context: context)
        }
    }

    @Test(.requiresMetal4, arguments: SDKExample.available) func prepareMakesTheResidencySet(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let device = try #require(MTLCreateSystemDefaultDevice())
        try module.node("probe").prepare(device: device)
        #expect(try module.node("probe").residencySet != nil)
        #expect(try module.node("invert").residencySet == nil)
        #expect(module.fixture.counter("probe_prepare") == 1)
    }

    /// As for the C module's: a failed `prepare` is not tried again, and leaves the node out of later plans.
    @Test(.requiresMetal4, arguments: SDKExample.available) func prepareFailureLeavesTheNodeOut(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let failure = NativeModuleError.prepareFailed("broken on purpose (failed)")
        #expect(throws: failure) { try module.node("broken").prepare(device: device) }
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 2, height: 2), pixelFormat: .r16Float))
        #expect(throws: failure) { try module.node("broken").configure(input: spec, context: NodeContext(hook: .main, size: spec.texture.size)) }
        #expect(module.fixture.counter("broken_prepare") == 1)
    }

    @Test(.requiresMetal4, arguments: SDKExample.available) func invertDrawsAsInvertNode(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let runner = try NodePassRunner()
        let input = try runner.texture(width: 7, height: 5) { x, y in SIMD4(Float(x) / 7, Float(y) / 5, 0.25, 0.75) }
        var drawn: [[SIMD4<Float>]] = []
        for node in try [module.node("invert"), InvertNode()] {
            try node.prepare(device: runner.device)
            let output = try runner.texture(width: 7, height: 5)
            try runner.run(textures: [input, output]) { encoder in
                node.encode(encoder, pass: runner.pass(input: input, output: output))
            }
            drawn.append(runner.pixels(of: output))
        }
        #expect(drawn[0] == drawn[1])
        #expect(module.fixture.counter("invert_encode") == 1)
    }

    /// The example's sampler through its bridge and `NativeMetal4SamplerNode`, linked as Flow links one: it inverts with
    /// the white its `encode` writes.
    @Test(.requiresMetal4, arguments: SDKExample.available) func samplerDrawsThroughItsLinkedFunction(_ example: SDKExample) async throws {
        let module = try await ActivatedSDKModule(example)
        let runner = try NodePassRunner()
        let sampler = try module.sampler()
        let pipeline = try runner.samplerPipeline(sampler)
        let input = try runner.texture(width: 7, height: 5) { x, y in SIMD4(Float(x) / 7, Float(y) / 5, 0.25, 0.75) }
        let output = try runner.texture(width: 7, height: 5)
        runner.encodeUniforms(sampler, state: nil)
        try runner.run(textures: [input, output]) { encoder in
            #expect(throws: Never.self) { try runner.dispatchSampler(pipeline, encoder, input: input, output: output) }
        }
        let error = runner.pixels(of: output)[8] - SIMD4<Float>(6.0 / 7, 4.0 / 5, 0.75, 0.75)
        #expect(max(error.max(), -error.min()) < 1e-6, "Pixel (1, 1)")
        #expect(module.fixture.counter("sampler_prepare") == 1)
        #expect(module.fixture.counter("sampler_encode") == 1)
    }
}
