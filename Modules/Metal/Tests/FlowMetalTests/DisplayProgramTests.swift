@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Testing

/// Uniforms and kernel variants; pure computation, no GPU.
struct DisplayProgramTests {
    static let size = PixelSize(width: 1920, height: 1080)

    static func program(_ format: VideoPixelFormat, location: ChromaLocation, size: PixelSize = size) throws -> DisplayProgram {
        let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited, chromaLocation: location)
        return try DisplayProgram(makePlan(source: size, format: format, color: color, output: size))
    }

    static func chroma(_ format: VideoPixelFormat, location: ChromaLocation, size: PixelSize = size) throws -> SIMD4<Float> {
        let program = try program(format, location: location, size: size)
        let chroma = format.planeSize(1, for: size)
        return program.uniforms(luma: size, chroma: chroma).chroma
    }

    @Test func chromaUniforms() throws {
        #expect(try Self.chroma(.nv12, location: .left) == SIMD4(1, 1, 0.25 / 960, 0))
        // Odd sizes round the chroma plane up, as the old 4:2:0-only formula did.
        let odd = PixelSize(width: 1919, height: 1079)
        #expect(try Self.chroma(.nv12, location: .left, size: odd) == SIMD4(1919 / 1920, 1079 / 1080, 0.25 / 960, 0))
        #expect(try Self.chroma(.p210, location: .topLeft) == SIMD4(1, 1, 0.25 / 960, 0))
        for location in ChromaLocation.allCases {
            #expect(try Self.chroma(.p410, location: location) == SIMD4(1, 1, 0, 0), "\(location)")
        }
    }

    @Test(arguments: [
        (VideoPixelFormat.nv12, Float(255)),
        (.nv24, 255),
        (.p010, 65_535 / 64),
        (.p410, 65_535 / 64),
        // Low bits: the 16-bit sample is the code value.
        (.yuv420p10, 65_535),
        (.yuv444p10, 65_535),
    ])
    func sampleUniformsFollowFormat(format: VideoPixelFormat, codeScale: Float) throws {
        let program = try Self.program(format, location: .left)
        #expect(program.planes == KernelPlanes(format.planeLayout))
        #expect(program.chromaPlane == 1)
        let chroma = format.planeSize(1, for: Self.size)
        #expect(program.uniforms(luma: Self.size, chroma: chroma).sample == SIMD4(codeScale, 0, 0, 0))
    }

    @Test("Textures in place of the planes: chroma maps from the decoded sizes past the luma texture's offset")
    func planeTextures() throws {
        let offset = TextureTransform(offset: SIMD2(0.25, 0))
        var plan = PlanePlans.luma(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size), factor: 2)
        plan.textures[0].transform = offset
        let program = DisplayProgram(plan, pass: plan.fused(1))
        #expect(program.planeTextures == .luma)
        #expect(program.planes == .biPlanar)
        // The scale compensates the luma's offset; chroma samples at the source position that coordinate shows.
        #expect(program.lumaX.z == -0.25)
        let alignment = try #require(PlaneAlignment(plan.fused(1).fetch, in: plan))
        let chroma = alignment.chroma(program.uniforms(luma: Self.size, chroma: PixelSize(width: 960, height: 540)).chroma)
        #expect(abs(chroma - SIMD4(1, 1, 0.25 / 960 + 0.25, 0)).max() < 1e-6)
        #expect(program.variant.planeTextures == .luma)
        #expect(program.variant.merge == .none)

        // NATIVE: one texture, whose offset the scale compensates too.
        var native = PlanePlans.merged(makePlan(source: Self.size, format: .yuv420p, color: .bt709, output: Self.size), to: .native)
        native.textures[1].transform = offset
        let converting = DisplayProgram(native, pass: native.fused(2))
        #expect(converting.input == .native)
        #expect(converting.lumaX.z == -0.25)
        let merging = DisplayProgram(native, pass: native.fused(0))
        #expect(merging.merge == .native)
        #expect(merging.planes == .triPlanar)
        #expect(merging.variant.merge == .native)
    }

    @Test("A Minimal plan's program reads the decoded planes with the variant it always had")
    func minimalKeepsItsVariant() throws {
        let program = try Self.program(.nv12, location: .left)
        let minimal = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
        #expect(PlaneAlignment(minimal.fused().fetch, in: minimal) == nil)
        #expect(program.variant == KernelVariant(matrix: .bt709, fullRange: false, bitDepth: 8))
    }

    /// A pipeline for each matrix a plan can have.
    @Test func specializesExactlyThePlanMatrices() {
        let specialized = Set(DisplayStep.YUVMatrix.allCases.map(KernelMatrix.init))
        #expect(specialized.count == KernelMatrix.allCases.count)
    }

    @Test func rejectsNodesAndTextures() {
        var node = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
        node.passes = [.node(NodePass(node: .init(index: 0, id: "test"), input: .main, output: .target))]
        #expect(throws: MetalError.self) { try DisplayProgram(node) }
        var texture = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
        texture.edit { $0.output = .texture(.output) }
        texture.textures = [DisplayTexture(name: .output, size: Self.size, pixelFormat: .rgba16Float)]
        #expect(throws: MetalError.self) { try DisplayProgram(texture) }
    }

    /// Three planes take the chroma size from plane 1 (Cr has the same), with the uniforms of two planes.
    @Test(arguments: [(VideoPixelFormat.yuv420p, VideoPixelFormat.nv12), (.yuv422p, .nv16), (.yuv444p, .nv24)])
    func triPlanarSamplesThreePlanes(format: VideoPixelFormat, biPlanar: VideoPixelFormat) throws {
        let program = try Self.program(format, location: .left)
        #expect(program.planes == .triPlanar)
        #expect(program.variant.planes == .triPlanar)
        #expect(program.chromaPlane == 1)
        let chroma = format.planeSize(1, for: Self.size)
        let uniforms = program.uniforms(luma: Self.size, chroma: chroma)
        #expect(uniforms.sample == SIMD4(255, 0, 0, 0))
        #expect(try uniforms.chroma == Self.chroma(biPlanar, location: .left))
    }

    /// Luma only samples one plane, with no chroma upsampling or offset.
    @Test(arguments: [(VideoPixelFormat.gray, Float(255)), (.gray10, 65_535 / 64)])
    func lumaSamplesOnePlane(format: VideoPixelFormat, codeScale: Float) throws {
        let program = try Self.program(format, location: .left)
        #expect(program.planes == .luma)
        #expect(program.chromaPlane == 0)
        let uniforms = program.uniforms(luma: Self.size, chroma: Self.size)
        #expect(uniforms.chroma == SIMD4(1, 1, 0, 0))
        #expect(uniforms.sample == SIMD4(codeScale, 0, 0, 0))
        #expect(program.variant.planes == .luma)
    }
}
