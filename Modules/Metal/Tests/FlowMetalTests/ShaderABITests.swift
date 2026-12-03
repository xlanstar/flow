@testable import FlowMetal
import FlowModuleAPI
import FlowShaderABI
import Metal
import Testing

/// Swift and the shaders share `Shaders/Include/Flow/ShaderABI.h`; these check what Swift adds on top of it.
struct ShaderABITests {
    @Test("Every variant sets each of flow_display's function constants once")
    func functionConstantsAreComplete() {
        let indices = KernelVariant(matrix: .bt709, fullRange: false, bitDepth: 8).functionConstants.map { constant in
            switch constant {
            case .bool(let index, _), .int(let index, _): index
            }
        }
        #expect(indices.sorted() == Array(0...FLOW_FC_MERGE))
    }

    @Test("The shaders' SDR white is the contract's")
    func sdrWhite() {
        #expect(Double(FLOW_SDR_WHITE) == DisplayStep.sdrWhite)
    }

    @Test("FlowFrameInfo has GLSL std140's layout: user shaders in either language read it")
    func frameInfoLayout() {
        #expect(MemoryLayout<FlowFrameInfo>.stride == 48)
        #expect(Metal4NodePass.frameInfoLength == 48)
        #expect(MemoryLayout<FlowFrameInfo>.offset(of: \.textureOffset) == 16)
        #expect(MemoryLayout<FlowFrameInfo>.offset(of: \.frame) == 24)
        #expect(MemoryLayout<FlowFrameInfo>.offset(of: \.random) == 28)
        #expect(MemoryLayout<FlowFrameInfo>.offset(of: \.transfer) == 32)
    }

    @Test("The header text compiles at run time, and FlowFrameInfo has the same size in MSL", .requiresMetal4)
    func headerCompiles() throws {
        let header = try #require(Metal4ShaderABI.header())
        #expect(!header.contains("#include \""))
        let source = header + """

        static_assert(sizeof(flow::FlowFrameInfo) == 48, "FlowFrameInfo's size in MSL");
        [[kernel]] void abi_probe(device float *out [[buffer(0)]], constant flow::FlowFrameInfo &info [[buffer(1)]]) {
            out[0] = flow::linearize(metal::float3(info.random), info.transfer).x;
        }
        """
        let device = try requireContext().device
        let descriptor = MTL4LibraryDescriptor()
        descriptor.source = source
        let library = try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeLibrary(descriptor: descriptor)
        #expect(library.functionNames == ["abi_probe"])
    }

    @Test("The uniforms keep the layout the argument table offsets assume")
    func uniformLayout() {
        #expect(MemoryLayout<DisplayUniforms>.size == 11 * 16)
        #expect(MemoryLayout<OverlayUniforms>.size == 5 * 16)
        #expect(MemoryLayout<DisplayUniforms>.alignment == 16)
    }
}
