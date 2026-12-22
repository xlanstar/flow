@testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Metal
import Synchronization
import Testing

/// Copies its input, or its first binding, scaled to normalized code values, into an output `factor` times its input's
/// size by nearest sampling: a node reading planes and bindings as `FlowGraph` places it
/// (docs/architecture/rendering.md#hook-points).
// @unchecked Sendable: immutable but for `multipliers`; Metal objects are used from one encoder at a time.
final class PlaneCopyNode: Metal4ShaderNode, @unchecked Sendable {
    let descriptor: NodeDescriptor
    private let factor: Int
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    /// The multiplier of what it read, each frame.
    let multipliers = Mutex<[Float]>([])
    /// `FlowFrameInfo` of each frame.
    let frameInfos = Mutex<[FlowFrameInfo]>([])

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    [[kernel]] void plane_copy(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                               constant float& multiplier [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
        const uint2 size = uint2(output.get_width(), output.get_height());
        if (any(pixel >= size)) {
            return;
        }
        constexpr sampler nearest(coord::normalized, filter::nearest, address::clamp_to_edge);
        const float4 color = input.sample(nearest, (float2(pixel) + 0.5f) / float2(size), level(0));
        output.write(float4(color.rgb * multiplier, 1.0f), pixel);
    }
    """

    init(_ id: String, at hook: Hook, factor: Int = 1, bindings: [DisplayTextureName] = []) throws {
        descriptor = NodeDescriptor(id: id, placement: .display(hook), bindings: bindings)
        self.factor = factor
        let device = try requireContext().device
        let library = try device.makeLibrary(source: Self.source, options: nil)
        state = try device.makeComputePipelineState(function: #require(library.makeFunction(name: "plane_copy")))
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxTextureBindCount = 2
        tableDescriptor.maxBufferBindCount = 1
        table = try device.makeArgumentTable(descriptor: tableDescriptor)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        let size = input.texture.size
        let output = TextureSpec(size: PixelSize(width: size.width * factor, height: size.height * factor), pixelFormat: .rgba16Float)
        return NodeTextures(output: NodeSpec(texture: output))
    }

    func setQuality(_ level: Int) {}

    func prepare(device: any MTLDevice) throws {}

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        let read = pass.bindings.first.map { ($0.texture, $0.multiplier) } ?? (pass.input, pass.inputMultiplier)
        multipliers.withLock { $0.append(read.1) }
        frameInfos.withLock { $0.append(pass.frameInfo) }
        pass.uniforms.storeBytes(of: read.1, as: Float.self)
        table.setTexture(read.0.gpuResourceID, index: 0)
        table.setTexture(pass.output.gpuResourceID, index: 1)
        table.setAddress(pass.uniformAddress, index: 0)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(
            threadsPerGrid: MTLSize(width: pass.output.width, height: pass.output.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
    }
}

/// Plans with nodes at the plane hooks as `FlowGraph` compiles them, from a Minimal one-pass plan at 1:1.
enum PlanePlans {
    static let copy = DisplayStep.Node(index: 0, id: "copy")

    /// `plan` converting `planes` with `chromaUpsample` after `passes` that write `textures`.
    static func with(
        _ plan: DisplayPlan,
        passes: [DisplayPass],
        textures: [DisplayTexture],
        planes: FusedPass.SourcePlanes,
        chromaUpsample: DisplayStep.ChromaUpsample?
    ) -> DisplayPlan {
        var plan = plan
        var last = plan.fused()
        guard case .source(var steps) = last.fetch else { preconditionFailure("A Minimal plan converts the source") }
        steps.chromaUpsample = chromaUpsample
        last.fetch = .sourceTextures(steps, planes: planes)
        plan.passes = passes + [.fused(last)]
        plan.textures = textures
        return plan
    }

    static func upsample(_ plan: DisplayPlan) -> DisplayStep.ChromaUpsample? {
        guard case .source(let steps) = plan.fused().fetch else { return nil }
        return steps.chromaUpsample
    }

    static func chromaSize(_ plan: DisplayPlan) -> PixelSize {
        plan.source.pixelFormat.chromaSubsampling?.chromaSize(for: plan.source.size) ?? plan.source.size
    }

    /// A node at `plane(luma)` writing `factor` times the luma in `format`.
    static func luma(_ plan: DisplayPlan, factor: Int, format: TextureFormat = .r16Float) -> DisplayPlan {
        let size = plan.source.size
        let luma = DisplayTexture(name: .luma, size: PixelSize(width: size.width * factor, height: size.height * factor), pixelFormat: format)
        let upsample = factor == 1 ? upsample(plan) : DisplayStep.ChromaUpsample(subsampling: .yuv420, location: plan.source.color.chromaLocation)
        return with(
            plan,
            passes: [.node(NodePass(node: copy, input: .plane(0), output: .texture(.luma)))],
            textures: [luma],
            planes: .separate(luma: .luma, chroma: nil),
            chromaUpsample: upsample
        )
    }

    /// A node at `plane(chroma)`, after merging the two chroma planes of a three-plane frame; chroma keeps the source's
    /// chroma location.
    static func chroma(_ plan: DisplayPlan) -> DisplayPlan {
        let size = chromaSize(plan)
        let transform = upsample(plan)?.transform(chromaSize: size) ?? .identity
        guard plan.source.pixelFormat.planeLayout == .triPlanar else {
            return with(
                plan,
                passes: [.node(NodePass(node: copy, input: .plane(1), output: .texture(.chroma)))],
                textures: [DisplayTexture(name: .chroma, size: size, pixelFormat: .rg16Float, transform: transform)],
                planes: .separate(luma: .plane(0), chroma: .chroma),
                chromaUpsample: upsample(plan)
            )
        }
        let chroma2 = DisplayTextureName("CHROMA2")
        let merge = PlaneMerge(planes: .separate(luma: .plane(0), chroma: nil), chromaUpsample: nil, output: .chroma)
        return with(
            plan,
            passes: [
                .fused(FusedPass(fetch: .planes(merge), output: .texture(.chroma))),
                .node(NodePass(node: copy, input: .chroma, output: .texture(chroma2))),
            ],
            textures: [.chroma, chroma2].map { DisplayTexture(name: $0, size: size, pixelFormat: .rg16Float, transform: transform) },
            planes: .separate(luma: .plane(0), chroma: chroma2),
            chromaUpsample: upsample(plan)
        )
    }

    /// A merge to `name` at luma size, as `output`, then a node, which the conversion reads.
    static func merged(_ plan: DisplayPlan, to output: PlaneMerge.Output) -> DisplayPlan {
        let name: DisplayTextureName = output == .native ? .native : .chromaScaled
        let copied = DisplayTextureName("\(name.rawValue)2")
        let merge = PlaneMerge(planes: .separate(luma: .plane(0), chroma: nil), chromaUpsample: upsample(plan), output: output)
        return with(
            plan,
            passes: [
                .fused(FusedPass(fetch: .planes(merge), output: .texture(name))),
                .node(NodePass(node: copy, input: name, output: .texture(copied))),
            ],
            textures: [name, copied].map { DisplayTexture(name: $0, size: plan.source.size, pixelFormat: output == .native ? .rgba16Float : .rg16Float) },
            planes: output == .native ? .native(copied) : .separate(luma: .plane(0), chroma: copied),
            chromaUpsample: nil
        )
    }
}

extension Metal4Tests {
    @Suite("Plane hooks")
    struct PlaneHookTests {
        static let size = PixelSize(width: 32, height: 16)

        /// Smooth luma, and chroma uniform in each 2×2 block.
        static func buffer(_ format: VideoPixelFormat) throws -> CVPixelBuffer {
            let scale = 1 << (format.bitDepth - 8)
            return try makePixelBuffer(format, range: .limited, size: size) { x, y in
                YCbCr(y: (40 + x * 5 + y * 3) * scale, cb: (90 + x / 2 * 4) * scale, cr: (200 - y / 2 * 6) * scale)
            }
        }

        static func render(_ plan: DisplayPlan, nodes: [any ShaderNode], buffer: CVPixelBuffer) throws -> Harness {
            let harness = try Harness(plan, nodes: nodes)
            harness.renderAndWait(makeFrame(buffer, color: .bt709))
            return harness
        }

        /// `plan` draws what the Minimal plan does, within one code.
        static func expectMinimal(_ plan: DisplayPlan, nodes: [any ShaderNode], format: VideoPixelFormat) throws {
            let buffer = try Self.buffer(format)
            let minimal = makePlan(source: Self.size, format: format, color: .bt709, output: Self.size)
            let reference = try render(minimal, nodes: [], buffer: buffer)
            let harness = try render(plan, nodes: nodes, buffer: buffer)
            #expect(harness.pipeline.lastEncodedPassCount == plan.passes.count)
            for y in 0..<Self.size.height {
                for x in 0..<Self.size.width {
                    let expected = readPixel(reference.presenter, x: x, y: y)
                    #expect(readPixel(harness.presenter, x: x, y: y).isClose(to: expected, tolerance: 1), "(\(x), \(y))")
                }
            }
        }

        static func minimal(_ format: VideoPixelFormat) -> DisplayPlan {
            makePlan(source: size, format: format, color: .bt709, output: size)
        }

        @Test("A luma node reads the decoded plane scaled to code values; a doubled luma converts with chroma at its size", arguments: [
            (VideoPixelFormat.nv12, 1), (.p010, 1), (.yuv420p10, 1), (.nv12, 2), (.yuv420p10, 2),
        ])
        func lumaNode(format: VideoPixelFormat, factor: Int) throws {
            for textureFormat in [TextureFormat.r16Float, .rgba16Float] {
                let node = try PlaneCopyNode("copy", at: .plane(.luma), factor: factor)
                let plan = PlanePlans.luma(Self.minimal(format), factor: factor, format: textureFormat)
                try Self.expectMinimal(plan, nodes: [node], format: format)
                #expect(node.multipliers.withLock(\.self) == [DisplayProgram.decodedMultiplier(format)])
            }
        }

        @Test("A node's frame constants: the source and video sizes, the source's transfer, frames counted")
        func frameInfo() throws {
            let node = try PlaneCopyNode("copy", at: .plane(.luma))
            let harness = try Harness(PlanePlans.luma(Self.minimal(.nv12), factor: 1), nodes: [node])
            let buffer = try Self.buffer(.nv12)
            harness.renderAndWait(makeFrame(buffer, color: .bt709, pts: 0))
            harness.renderAndWait(makeFrame(buffer, color: .bt709, pts: 1))
            let infos = node.frameInfos.withLock(\.self)
            let size = SIMD4(Float(Self.size.width), Float(Self.size.height), Float(Self.size.width), Float(Self.size.height))
            #expect(infos.map(\.size) == [size, size])
            #expect(infos.map(\.frame) == [0, 1])
            #expect(infos.map(\.transfer) == [FLOW_TRANSFER_SDR, FLOW_TRANSFER_SDR])
        }

        @Test("A chroma node reads Cb and Cr in one texture, merged from two planes for three-plane frames", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p, .yuv420p10, .yuv444p10,
        ])
        func chromaNode(format: VideoPixelFormat) throws {
            let node = try PlaneCopyNode("copy", at: .plane(.chroma))
            try Self.expectMinimal(PlanePlans.chroma(Self.minimal(format)), nodes: [node], format: format)
            // The merge writes normalized code values.
            let expected = format.planeLayout == .triPlanar ? 1 : DisplayProgram.decodedMultiplier(format)
            #expect(node.multipliers.withLock(\.self) == [expected])
        }

        @Test("Chroma at luma size and NATIVE merge without converting; the conversion reads what nodes made of them", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p, .gray10,
        ])
        func mergedPlanes(format: VideoPixelFormat) throws {
            let minimal = Self.minimal(format)
            try Self.expectMinimal(PlanePlans.merged(minimal, to: .native), nodes: [PlaneCopyNode("copy", at: .native)], format: format)
            guard format.planeLayout != .luma else { return }
            let scaled = PlanePlans.merged(minimal, to: .chroma)
            try Self.expectMinimal(scaled, nodes: [PlaneCopyNode("copy", at: .planeScaled(.chroma))], format: format)
        }

        @Test("A node binds a decoded plane, scaled to code values, beside its input", arguments: [
            VideoPixelFormat.nv12, .p010, .yuv420p10,
        ])
        func bindsDecodedLuma(format: VideoPixelFormat) throws {
            let main2 = DisplayTextureName("MAIN2")
            var plan = Self.minimal(format)
            var last = plan.fused()
            let first = FusedPass(fetch: last.fetch, output: .texture(.main))
            last.fetch = .texture(main2)
            plan.passes = [.fused(first), .node(NodePass(node: PlanePlans.copy, input: .main, output: .texture(main2), bindings: [.plane(0)])), .fused(last)]
            plan.textures = [.main, main2].map { DisplayTexture(name: $0, size: Self.size, pixelFormat: .rgba16Float) }
            let node = try PlaneCopyNode("copy", at: .main, bindings: [.luma])
            let harness = try Self.render(plan, nodes: [node], buffer: Self.buffer(format))

            #expect(node.multipliers.withLock(\.self) == [DisplayProgram.decodedMultiplier(format)])
            // Luma code values as red, the conversion of the node's output being the identity on R'G'B'.
            let scale = 1 << (format.bitDepth - 8)
            for x in [0, 7, 31] {
                let code = Double((40 + x * 5 + 3) * scale) / Double((1 << format.bitDepth) - 1)
                #expect(abs(readPixel(harness.presenter, x: x, y: 1).red - Int((code * 255).rounded())) <= 1, "x \(x)")
            }
        }
    }
}
