@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Metal
import Testing

/// Multi-pass plans as `FlowGraph` compiles them with nodes (docs/architecture/rendering.md#hook-points), from a
/// Minimal one-pass plan.
enum MultiPassPlans {
    static let main2 = DisplayTextureName("MAIN2")

    /// `nodes` nodes at `main`: the source to `MAIN`, each node to the next `MAIN<n>`, then `scale` (and the overlay)
    /// to the target.
    static func main(_ plan: DisplayPlan, nodes: Int) -> DisplayPlan {
        var plan = plan
        let names = [DisplayTextureName.main] + (0..<nodes).map { DisplayTextureName("MAIN\($0 + 2)") }
        var last = plan.fused()
        var passes = [DisplayPass.fused(FusedPass(fetch: last.fetch, output: .texture(.main)))]
        for index in 0..<nodes {
            passes.append(.node(NodePass(node: .init(index: index, id: "invert"), input: names[index], output: .texture(names[index + 1]))))
        }
        last.fetch = .texture(names[nodes])
        passes.append(.fused(last))
        plan.passes = passes
        plan.textures = names.map { DisplayTexture(name: $0, size: plan.source.size, pixelFormat: .rgba16Float) }
        plan.writesOutput = overlays(plan)
        return plan
    }

    /// One node at `scaled`: the source to `SCALED` at the output size, then the node, to the target without an
    /// overlay, else to `SCALED2` and the overlay to the target.
    static func scaled(_ plan: DisplayPlan) -> DisplayPlan {
        var plan = plan
        var first = plan.fused()
        let overlay = first.overlay
        first.overlay = nil
        first.output = .texture(.scaled)
        let scaled2 = DisplayTextureName("SCALED2")
        plan.passes = [
            .fused(first),
            .node(NodePass(node: .init(index: 0, id: "invert"), input: .scaled, output: overlay == nil ? .target : .texture(scaled2))),
        ]
        plan.textures = [DisplayTexture(name: .scaled, size: plan.output.size, pixelFormat: .rgba16Float)]
        if let overlay {
            plan.passes.append(.fused(FusedPass(fetch: .texture(scaled2), overlay: overlay, output: .target)))
            plan.textures.append(DisplayTexture(name: scaled2, size: plan.output.size, pixelFormat: .rgba16Float))
            plan.writesOutput = true
        }
        return plan
    }

    /// A sampler at `scale`: the source to `MAIN`, then `scale` with the sampler as its filter, and the steps after it,
    /// to the target.
    static func sampled(_ plan: DisplayPlan) -> DisplayPlan {
        var plan = plan
        var scaled = plan.fused()
        let first = FusedPass(fetch: scaled.fetch, output: .texture(.main))
        scaled.fetch = .sampler(node: .init(index: 0, id: "sampler", isSampler: true), input: .main)
        plan.passes = [.fused(first), .fused(scaled)]
        plan.textures = [DisplayTexture(name: .main, size: plan.source.size, pixelFormat: .rgba16Float)]
        plan.writesOutput = overlays(plan)
        return plan
    }

    /// A sampler at `scaled`: the source to `SCALED`, then the sampler, and the steps after it, to the target.
    static func scaledSampler(_ plan: DisplayPlan) -> DisplayPlan {
        var plan = plan
        var first = plan.fused()
        first.output = .texture(.scaled)
        let sampler = FusedPass(fetch: .sampler(node: .init(index: 0, id: "sampler", isSampler: true), input: .scaled), output: .target)
        plan.passes = [.fused(first), .fused(sampler)]
        plan.textures = [DisplayTexture(name: .scaled, size: plan.output.size, pixelFormat: .rgba16Float)]
        return plan
    }

    /// A sampler at `overlay`, from an overlaid plan: the source through the overlay to `OVERLAY` at the output size,
    /// then the sampler to the target.
    static func overlaySampler(_ plan: DisplayPlan) -> DisplayPlan {
        var plan = plan
        var first = plan.fused()
        first.output = .texture(.overlay)
        let sampler = FusedPass(fetch: .sampler(node: .init(index: 0, id: "sampler", isSampler: true), input: .overlay), output: .target)
        plan.passes = [.fused(first), .fused(sampler)]
        plan.textures = [DisplayTexture(name: .overlay, size: plan.output.size, pixelFormat: .rgba16Float)]
        plan.writesOutput = true
        return plan
    }

    static func overlays(_ plan: DisplayPlan) -> Bool {
        plan.passes.contains { $0.overlay != nil }
    }
}

/// An `InvertNode` that records each frame's `Metal4NodePass`.
final class RecordingNode: Metal4ShaderNode, @unchecked Sendable {
    private let node: InvertNode
    private(set) var passes: [Pass] = []

    /// What one `encode` got.
    struct Pass {
        var transform: TextureTransform
        var uniforms: UInt64
        var state: ObjectIdentifier?
    }
    var descriptor: NodeDescriptor { node.descriptor }
    var runtime: RuntimeID { node.runtime }

    init(_ node: InvertNode) {
        self.node = node
    }

    func configure(input: NodeSpec, context: NodeContext) -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}
    func prepare(device: any MTLDevice) throws { try node.prepare(device: device) }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        passes.append(Pass(transform: pass.inputTransform, uniforms: pass.uniformAddress, state: pass.state.map(ObjectIdentifier.init)))
        node.encode(encoder, pass: pass)
    }
}

/// Inverts through two scratch textures, a barrier between each of its three dispatches: input → inverted → copied
/// (inverted twice) → output.
final class ScratchNode: Metal4ShaderNode, @unchecked Sendable {
    let descriptor = NodeDescriptor(id: "scratch", placement: .display(.main))
    private let kernel: InvertKernel
    private(set) var scratch: [[any MTLTexture]] = []

    init(context: Metal4Context) throws {
        kernel = try InvertKernel(context: context)
    }

    func configure(input: NodeSpec, context: NodeContext) -> NodeTextures {
        NodeTextures(output: input, scratch: [
            ScratchTexture(size: input.texture.size, format: .rgba16Float),
            ScratchTexture(size: input.texture.size, format: .rgba32Float),
        ])
    }

    func setQuality(_ level: Int) {}
    func prepare(device: any MTLDevice) throws { try kernel.check(device) }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        scratch.append(pass.scratch)
        kernel.dispatch(encoder, input: pass.input, output: pass.scratch[0])
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
        kernel.dispatch(encoder, input: pass.scratch[0], output: pass.scratch[1])
        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: [.device])
        kernel.dispatch(encoder, input: pass.scratch[1], output: pass.output)
    }
}

/// A sampler whose function has `body`, compiled from source under a name of its own; it writes `uniforms` each frame.
final class SourceSampler: Metal4SamplerNode, @unchecked Sendable {
    /// `input` bilinear, as the built-in `scale`.
    static let bilinear = "constexpr sampler s(filter::linear, address::clamp_to_edge); return input.sample(s, position, level(0));"

    let descriptor: NodeDescriptor
    let functionKey: String
    private let body: String
    private let uniforms: SIMD4<Float>
    /// The state of each `encode`.
    private(set) var states: [ObjectIdentifier?] = []

    /// `functionKey`, `id` by default, keys the pipeline cache, so differs with `body`.
    init(_ id: String, at hook: Hook = .scale, body: String, uniforms: SIMD4<Float> = .zero, functionKey: String? = nil) {
        descriptor = NodeDescriptor(id: id, placement: .display(hook), isSampler: true)
        self.functionKey = functionKey ?? id
        self.body = body
        self.uniforms = uniforms
    }

    func configure(input: NodeSpec, context: NodeContext) -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}

    func prepare(device: any MTLDevice) throws -> MTL4FunctionDescriptor {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        [[visible]] float4 test_sample(texture2d<float> input, float2 position, float2 scale, constant void *uniforms) {
            constant float4 &u = *static_cast<constant float4 *>(uniforms);
            \(body)
        }
        """
        let function = MTL4LibraryFunctionDescriptor()
        function.name = "test_sample"
        function.library = try device.makeLibrary(source: source, options: nil)
        return function
    }

    func encode(uniforms: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?) {
        states.append(state.map(ObjectIdentifier.init))
        uniforms.storeBytes(of: self.uniforms, as: SIMD4<Float>.self)
    }
}

/// A `NodeTextures.state`.
final class TestNodeState: NodeState {}

/// A node of another runtime.
final class ForeignNode: ShaderNode {
    let descriptor = NodeDescriptor(id: "foreign", placement: .display(.main))
    let runtime = RuntimeID("foreign")
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}
}

extension Metal4Tests {
    @Suite("Multi-pass")
    struct MultiPassTests {
        static let size = PixelSize(width: 32, height: 16)
        static let color = YCbCr(y: 81, cb: 90, cr: 240)

        static func invert(_ rgb: RGB) -> RGB {
            RGB(red: 255 - rgb.red, green: 255 - rgb.green, blue: 255 - rgb.blue)
        }

        static func nodes(_ count: Int) throws -> [any ShaderNode] {
            let context = try requireContext()
            return try (0..<count).map { _ in try InvertNode(id: "invert", hook: .main, context: context) }
        }

        static func render(_ harness: Harness, _ buffer: CVPixelBuffer, overlay: OverlayFrame? = nil) {
            harness.pipeline.render(makeFrame(buffer, color: .bt709), overlay: overlay, for: vsync())
            harness.submitter.waitUntilIdle()
        }

        @Test("Nodes at main run between the built-in passes; textures whose lifetimes do not overlap share memory", arguments: [1, 2, 3])
        func mainNodes(count: Int) throws {
            // Letterboxed, so the scale pass places the inverted picture and keeps the bars black.
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            let plan = MultiPassPlans.main(makePlan(source: source, format: .nv12, color: .bt709, output: Self.size), nodes: count)
            let harness = try Harness(plan, nodes: Self.nodes(count))
            Self.render(harness, buffer)

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            let expected = count.isMultiple(of: 2) ? video : Self.invert(video)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: expected, tolerance: 1))
            #expect(readPixel(harness.presenter, x: 2, y: 8) == RGB(red: 0, green: 0, blue: 0))
            #expect(harness.pipeline.lastEncodedPassCount == count + 2)
            #expect(harness.connection.statistics.lastPassCount == count + 2)

            let resources = try #require(harness.pipeline.encoder.resources)
            // MAIN and MAIN3 (and MAIN2 and MAIN4) never live in the same pass.
            #expect(resources.textures.count == count + 1)
            #expect(resources.heapBytes == (count == 1 ? resources.textureBytes : resources.textureBytes / (count + 1) * 2))
        }

        @Test("A node's pass gets its input's offset and a uniform region of its own in each frame")
        func nodePass() throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
            var plan = MultiPassPlans.main(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size), nodes: 1)
            plan.textures[0].transform = TextureTransform(offset: SIMD2(0.25, 0))
            let node = try RecordingNode(InvertNode(id: "invert", hook: .main, context: requireContext()))
            let harness = try Harness(plan, nodes: [node])
            harness.pipeline.render(makeFrame(buffer, color: .bt709), overlay: nil, for: vsync())
            harness.pipeline.render(makeFrame(buffer, color: .bt709, pts: 1), overlay: nil, for: vsync())
            harness.submitter.waitUntilIdle()

            try #require(node.passes.count == 2)
            #expect(node.passes.allSatisfy { $0.transform.offset == SIMD2(0.25, 0) })
            let resources = try #require(harness.pipeline.encoder.resources)
            func region(slot: Int, pass: Int) -> UInt64 {
                resources.uniforms.gpuAddress + UInt64(resources.uniformOffset(slotOffset: slot * DisplayEncoder.uniformStride, pass: pass))
            }
            let slots = 0..<FrameSubmitter.maxFramesInFlight
            // Three passes, each with a region of its own in each frame; the node's is the second.
            #expect(Set(slots.flatMap { slot in (0..<3).map { region(slot: slot, pass: $0) } }).count == slots.count * 3)
            #expect(node.passes.allSatisfy { pass in slots.contains { region(slot: $0, pass: 1) == pass.uniforms } })
        }

        @Test("A node's scratch textures are its pass's alone: in the heap, aliasing textures of other passes", arguments: [1, 2])
        func scratchTextures(count: Int) throws {
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            var plan = MultiPassPlans.main(makePlan(source: source, format: .nv12, color: .bt709, output: Self.size), nodes: count)
            let scratch = [ScratchTexture(size: source, format: .rgba16Float), ScratchTexture(size: source, format: .rgba32Float)]
            for index in 1...count {
                guard case .node(var pass) = plan.passes[index] else { continue }
                pass.scratch = scratch
                plan.passes[index] = .node(pass)
            }
            let context = try requireContext()
            let nodes = try (0..<count).map { _ in try ScratchNode(context: context) }
            let harness = try Harness(plan, nodes: nodes)
            Self.render(harness, buffer)

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: count == 1 ? Self.invert(video) : video, tolerance: 1))
            let given = try #require(nodes[0].scratch.first)
            #expect(given.map(\.pixelFormat) == [.rgba16Float, .rgba32Float])
            #expect(given.allSatisfy { $0.width == source.width && $0.height == source.height && $0.heap != nil })
            let resources = try #require(harness.pipeline.encoder.resources)
            let access = DisplayEncoder.access(of: plan.passes[1], writesOutput: false, in: plan, resources: resources)
            let ranges = given.map { PassAccess.Memory.heap($0.heapOffset..<($0.heapOffset + $0.allocatedSize)) }
            #expect(ranges.allSatisfy { access.reads.contains($0) && access.writes.contains($0) })
            // The second node's scratch textures share memory with MAIN and the first node's, which live in other passes.
            let scratchBytes = given.reduce(0) { $0 + $1.allocatedSize }
            let table = resources.textures.reduce(0) { $0 + $1.allocatedSize }
            #expect(resources.heapBytes == (count == 1 ? table + scratchBytes : resources.textureBytes - scratchBytes - table / 3))
        }

        @Test("A node at scaled writes the target: the letterbox is inverted too")
        func scaledNodeWritesTheTarget() throws {
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            let plan = MultiPassPlans.scaled(makePlan(source: source, format: .nv12, color: .bt709, output: Self.size))
            let harness = try Harness(plan, nodes: [InvertNode(id: "invert", hook: .scaled, context: requireContext())])
            Self.render(harness, buffer)

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: Self.invert(video), tolerance: 1))
            #expect(readPixel(harness.presenter, x: 2, y: 8) == RGB(red: 255, green: 255, blue: 255))
            #expect(harness.pipeline.lastEncodedPassCount == 2)
        }

        @Test("A sampler is the scale pass's filter: it places, rotates, and letterboxes as bilinear does")
        func samplerPass() throws {
            let source = PixelSize(width: 16, height: 8)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { x, _ in
                x < 8 ? Self.color : YCbCr(y: 180, cb: 160, cr: 100)
            }
            let minimal = makePlan(source: source, format: .nv12, color: .bt709, rotation: .clockwise90, output: Self.size)
            let reference = try Harness(minimal)
            Self.render(reference, buffer)
            let harness = try Harness(MultiPassPlans.sampled(minimal), nodes: [SourceSampler("bilinear", body: SourceSampler.bilinear)])
            Self.render(harness, buffer)

            #expect(harness.pipeline.lastEncodedPassCount == 2)
            for y in 0..<Self.size.height {
                for x in 0..<Self.size.width {
                    let expected = readPixel(reference.presenter, x: x, y: y)
                    #expect(readPixel(harness.presenter, x: x, y: y).isClose(to: expected, tolerance: 1), "(\(x), \(y))")
                }
            }
        }

        @Test("A sampler gets the input's offset and the mirroring in its position, as bilinear does")
        func samplerOffset() throws {
            let source = PixelSize(width: 16, height: 8)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { x, y in
                YCbCr(y: 32 + x * 12, cb: 64 + y * 16, cr: 128)
            }
            let minimal = makePlan(source: source, format: .nv12, color: .bt709, mirrored: true, output: Self.size)
            let offset = TextureTransform(offset: SIMD2(3.0 / 16, 1.0 / 8))
            var plan = MultiPassPlans.main(minimal, nodes: 0)
            plan.textures[0].transform = offset
            let reference = try Harness(plan)
            Self.render(reference, buffer)
            var sampled = MultiPassPlans.sampled(minimal)
            sampled.textures[0].transform = offset
            let harness = try Harness(sampled, nodes: [SourceSampler("bilinear", body: SourceSampler.bilinear)])
            Self.render(harness, buffer)

            for y in 0..<Self.size.height {
                for x in 0..<Self.size.width {
                    let expected = readPixel(reference.presenter, x: x, y: y)
                    #expect(readPixel(harness.presenter, x: x, y: y).isClose(to: expected, tolerance: 1), "(\(x), \(y))")
                }
            }
        }

        @Test("The sampler's scale is input texels per drawn pixel along each input axis", arguments: [1, 2])
        func samplerScale(outputScale: Int) throws {
            let source = PixelSize(width: 16, height: 8)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            let output = PixelSize(width: 64 * outputScale, height: 16 * outputScale)
            var plan = makePlan(source: source, format: .nv12, color: .bt709, rotation: .clockwise90, output: output)
            // Stretched over the whole output: the input's 16 columns down 16 rows, its 8 rows across 64 columns.
            plan.geometry.destination = PixelRect(x: 0, y: 0, width: output.width, height: output.height)
            let sampler = SourceSampler("scale", body: "return float4(scale * 0.5f, 0.0f, 1.0f);")
            let harness = try Harness(MultiPassPlans.sampled(plan), nodes: [sampler])
            Self.render(harness, buffer)
            let expected = RGB(red: 128 / outputScale, green: 16 / outputScale, blue: 0)
            #expect(readPixel(harness.presenter, x: output.width / 2, y: output.height / 2).isClose(to: expected, tolerance: 1))
        }

        @Test("A new overlay on the same frame redraws a sampler's pass from OUTPUT")
        func samplerRedraw() throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
            let plan = MultiPassPlans.sampled(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
            #expect(plan.writesOutput)
            let sampler = SourceSampler("constant", body: "return u;", uniforms: SIMD4(0.25, 0.5, 0.75, 1))
            let harness = try Harness(plan, nodes: [sampler])
            let red = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(255, 0, 0, 255) }
            let target = OverlayTarget(size: Self.size, video: PixelRect(x: 0, y: 0, width: 32, height: 16))
            let picture = RGB(red: 64, green: 128, blue: 191)

            Self.render(harness, buffer, overlay: OverlayFrame(image: red, rect: PixelRect(x: 0, y: 0, width: 8, height: 8), target: target))
            #expect(readPixel(harness.presenter, x: 4, y: 4) == RGB(red: 255, green: 0, blue: 0))
            Self.render(harness, buffer, overlay: OverlayFrame(image: red, rect: PixelRect(x: 24, y: 8, width: 8, height: 8), target: target))
            #expect(harness.connection.statistics.framesRedrawn == 1)
            #expect(readPixel(harness.presenter, x: 4, y: 4).isClose(to: picture, tolerance: 1))
            #expect(readPixel(harness.presenter, x: 28, y: 12) == RGB(red: 255, green: 0, blue: 0))
        }

        @Test("A sampler at another hook fetches its pass 1:1, with uniforms it writes each frame")
        func scaledSampler() throws {
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            let plan = MultiPassPlans.scaledSampler(makePlan(source: source, format: .nv12, color: .bt709, output: Self.size))
            let invert = "return float4(u.rgb - input.read(uint2(position * float2(input.get_width(), input.get_height()))).rgb, 1.0f);"
            let sampler = SourceSampler("invert", at: .scaled, body: invert, uniforms: SIMD4(repeating: 1))
            let harness = try Harness(plan, nodes: [sampler])
            Self.render(harness, buffer)

            let video = expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 16, y: 8).isClose(to: Self.invert(video), tolerance: 1))
            #expect(readPixel(harness.presenter, x: 2, y: 8) == RGB(red: 255, green: 255, blue: 255))
            #expect(harness.pipeline.lastEncodedPassCount == 2)
        }

        @Test("A new overlay on the same frame redraws from OUTPUT; a new frame runs every pass (ADR 25)")
        func overlayRedrawReusesOutput() throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
            let plan = MultiPassPlans.main(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)), nodes: 1)
            #expect(plan.writesOutput)
            let harness = try Harness(plan, nodes: Self.nodes(1))
            let red = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(255, 0, 0, 255) }
            let blue = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(0, 0, 255, 255) }
            let target = OverlayTarget(size: Self.size, video: PixelRect(x: 0, y: 0, width: 32, height: 16))
            let left = OverlayFrame(image: red, rect: PixelRect(x: 0, y: 0, width: 8, height: 8), target: target)
            let right = OverlayFrame(image: blue, rect: PixelRect(x: 24, y: 8, width: 8, height: 8), target: target)
            let video = Self.invert(expectedRGB(Self.color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8))

            Self.render(harness, buffer, overlay: left)
            #expect(readPixel(harness.presenter, x: 4, y: 4) == RGB(red: 255, green: 0, blue: 0))
            #expect(harness.connection.statistics.framesRedrawn == 0)
            #expect(harness.pipeline.lastEncodedPassCount == 3)

            // The red overlay is gone: OUTPUT kept the picture before it.
            Self.render(harness, buffer, overlay: right)
            #expect(harness.connection.statistics.framesRedrawn == 1)
            #expect(harness.pipeline.lastEncodedPassCount == 1)
            #expect(readPixel(harness.presenter, x: 4, y: 4).isClose(to: video, tolerance: 1))
            #expect(readPixel(harness.presenter, x: 28, y: 12) == RGB(red: 0, green: 0, blue: 255))

            Self.render(harness, buffer, overlay: nil)
            #expect(harness.connection.statistics.framesRedrawn == 2)
            #expect(readPixel(harness.presenter, x: 28, y: 12).isClose(to: video, tolerance: 1))

            // Another frame (pool reuse: same buffer, new time) runs every pass.
            harness.pipeline.render(makeFrame(buffer, color: .bt709, pts: 1), overlay: left, for: vsync())
            harness.submitter.waitUntilIdle()
            #expect(harness.connection.statistics.framesRedrawn == 2)
            #expect(harness.pipeline.lastEncodedPassCount == 3)
        }

        @Test("A redraw from the rgb10a2Unorm OUTPUT matches the first draw within 1 LSB, out-of-range picture included")
        func redrawFromUnormOutputMatchesFirstDraw() throws {
            // Limited range down to code 1 and up to 254, past black and white once inverted.
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { x, y in
                YCbCr(y: 1 + (x + y * Self.size.width) * 253 / (Self.size.area - 1), cb: 16 + x * 7, cr: 240 - y * 14)
            }
            let minimal = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
            let plan = MultiPassPlans.main(dithered(overlaid(minimal)), nodes: 1)
            #expect(plan.keptOutputFormat == .rgb10a2Unorm)
            let harness = try Harness(plan, nodes: Self.nodes(1))
            #expect(harness.pipeline.encoder.resources?.keptOutput?.pixelFormat == .rgb10a2Unorm)
            // Alpha across, premultiplied white on the top half and black on the bottom.
            let image = try makeOverlayImage(size: Self.size) { x, y in
                let alpha = UInt8(x * 255 / (Self.size.width - 1))
                let value = y < Self.size.height / 2 ? alpha : 0
                return SIMD4(value, value, value, alpha)
            }
            let target = OverlayTarget(size: Self.size, video: PixelRect(x: 0, y: 0, width: Self.size.width, height: Self.size.height))
            let overlay = OverlayFrame(image: image, rect: target.video, target: target)

            Self.render(harness, buffer, overlay: overlay)
            #expect(harness.connection.statistics.framesRedrawn == 0)
            let first = (0..<Self.size.area).map { readPixel(harness.presenter, x: $0 % Self.size.width, y: $0 / Self.size.width) }
            Self.render(harness, buffer, overlay: overlay)
            #expect(harness.connection.statistics.framesRedrawn == 1)
            for (index, expected) in first.enumerated() {
                let (x, y) = (index % Self.size.width, index / Self.size.width)
                #expect(readPixel(harness.presenter, x: x, y: y).isClose(to: expected, tolerance: 1), "(\(x), \(y))")
            }
        }

        @Test("Nodes after the overlay read the picture unclamped with or without one; OUTPUT stays rgba16Float")
        func nodesAfterOverlayReadUnclamped() throws {
            // Super-white: R'G'B' about 1.087, which the node halves.
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in YCbCr(y: 254, cb: 128, cr: 128) }
            let plan = MultiPassPlans.overlaySampler(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
            #expect(plan.keptOutputFormat == .rgba16Float)
            let half = "return float4(input.read(uint2(position * float2(input.get_width(), input.get_height()))).rgb * 0.5f, 1.0f);"
            let harness = try Harness(plan, nodes: [SourceSampler("half", at: .overlay, body: half)])
            #expect(harness.pipeline.encoder.resources?.keptOutput?.pixelFormat == .rgba16Float)
            let black = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(0, 0, 0, 128) }
            let target = OverlayTarget(size: Self.size, video: PixelRect(x: 0, y: 0, width: 32, height: 16))
            let overlay = OverlayFrame(image: black, rect: PixelRect(x: 0, y: 0, width: 8, height: 8), target: target)
            let unclamped = Int((1.087 / 2 * 255).rounded())

            Self.render(harness, buffer)
            #expect(readPixel(harness.presenter, x: 20, y: 12).isClose(to: RGB(red: unclamped, green: unclamped, blue: unclamped), tolerance: 1))
            Self.render(harness, buffer, overlay: overlay)
            #expect(harness.connection.statistics.framesRedrawn == 1)
            #expect(readPixel(harness.presenter, x: 20, y: 12).isClose(to: RGB(red: unclamped, green: unclamped, blue: unclamped), tolerance: 1))
        }

        @Test("Frames hold the plan's resources and its nodes' states until the GPU finishes them")
        func framesHoldResources() throws {
            let plan = MultiPassPlans.main(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size), nodes: 1)
            try Self.expectFramesHold(plan, nodes: Self.nodes(1), resources: true)
        }

        @Test("Frames of a plan of one pass hold its sampler's state until the GPU finishes them")
        func framesHoldSamplerStates() throws {
            // The sampler fetches a decoded plane: the plan's one pass, without `DisplayResources`.
            var plan = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
            var pass = plan.fused()
            pass.fetch = .sampler(node: .init(index: 0, id: "sampler", isSampler: true), input: .plane(0))
            plan.passes = [.fused(pass)]
            try Self.expectFramesHold(plan, nodes: [SourceSampler("one-pass", body: SourceSampler.bilinear)], resources: false)
        }

        /// A frame of `plan`'s pipeline holds the state given to its node, and `DisplayResources` if `hasResources`.
        static func expectFramesHold(_ plan: DisplayPlan, nodes: [any ShaderNode], resources hasResources: Bool) throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
            let runtime = try Metal4DisplayRuntime(context: requireContext())
            let presenter = OffscreenPresenter(size: plan.output.size, pixelFormat: plan.output.pixelFormat)
            let connection = try connect(runtime, presenter)
            var pipeline = try connection.makePipeline(plan, nodes: nodes, states: [TestNodeState()]) as? Metal4DisplayPipeline
            weak let resources = pipeline?.encoder.resources
            weak let state = pipeline?.encoder.states.first.flatMap(\.self)
            #expect((resources != nil) == hasResources && state != nil)
            pipeline?.render(makeFrame(buffer, color: .bt709), overlay: nil, for: vsync())
            // As on the Render thread: the pipeline goes while its frame may still be on the GPU.
            pipeline = nil
            #expect((resources != nil) == hasResources && state != nil, "The frame's slot holds them")
            connection.submitter.waitUntilIdle()
            // Acquiring a slot releases the finished ones.
            if let slot = connection.submitter.acquireSlot() { connection.submitter.abandon(slot) }
            #expect(resources == nil && state == nil)
        }

        @Test("Each node pass and sampler fetch encodes with its node's state for the plan")
        func nodeStates() throws {
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.color }
            let base = makePlan(source: source, format: .nv12, color: .bt709, output: Self.size)
            let node = try RecordingNode(InvertNode(id: "invert", hook: .main, context: requireContext()))
            let state = TestNodeState()
            let harness = try Harness(MultiPassPlans.main(base, nodes: 1), nodes: [node], states: [state])
            Self.render(harness, buffer)
            #expect(node.passes.map(\.state) == [ObjectIdentifier(state)])

            let sampler = SourceSampler("state", at: .scaled, body: "return u;", uniforms: SIMD4(repeating: 1))
            let sampled = try Harness(MultiPassPlans.scaledSampler(base), nodes: [sampler], states: [state])
            Self.render(sampled, buffer)
            #expect(sampler.states == [ObjectIdentifier(state)])
        }
    }
}

extension Metal4Tests.MultiPassTests {
    @Test("Samplers of one type and id link their own functions under different function keys")
    func samplerFunctionKeys() throws {
        let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.color }
        let plan = MultiPassPlans.sampled(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size))
        for (key, expected) in [("red", RGB(red: 255, green: 0, blue: 0)), ("green", RGB(red: 0, green: 255, blue: 0))] {
            let color = key == "red" ? "float4(1, 0, 0, 1)" : "float4(0, 1, 0, 1)"
            let sampler = SourceSampler("function-key", body: "return \(color);", functionKey: "function-key/\(key)")
            let harness = try Harness(plan, nodes: [sampler])
            Self.render(harness, buffer)
            #expect(readPixel(harness.presenter, x: 16, y: 8) == expected, "\(key)")
        }
    }
}
