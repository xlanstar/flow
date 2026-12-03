import FlowGLSL
import Foundation
import Metal

/// The GLSL of `Shaders/<name>`.
func shaderSource(_ name: String) throws -> String {
    guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Shaders") else {
        throw MetalError.missingShader(name)
    }
    return try String(contentsOf: url, encoding: .utf8)
}

/// Builds translated MSL into pipelines with Metal 4 and reports the bindings Metal sees.
struct MetalCompiler {
    let device: any MTLDevice
    let compiler: any MTL4Compiler

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw MetalError.noMetal4 }
        self.device = device
        compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
    }

    func library(_ source: String) throws -> any MTLLibrary {
        let descriptor = MTL4LibraryDescriptor()
        descriptor.source = source
        return try compiler.makeLibrary(descriptor: descriptor)
    }

    func computePipeline(_ shader: MSLShader) throws -> any MTLComputePipelineState {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = try function(shader.entryPoint, in: library(shader.source))
        descriptor.options = reflectionOptions
        return try compiler.makeComputePipelineState(descriptor: descriptor)
    }

    /// Bindings of `shader`'s fragment function, drawn after a full-screen triangle.
    func fragmentBindings(_ shader: MSLShader) throws -> [any MTLBinding] {
        let vertex = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 full_screen(uint id [[vertex_id]]) {
            return float4(float2((id << 1) & 2, id & 2) * 2.0 - 1.0, 0.0, 1.0);
        }
        """
        let descriptor = MTL4RenderPipelineDescriptor()
        descriptor.vertexFunctionDescriptor = try function("full_screen", in: library(vertex))
        descriptor.fragmentFunctionDescriptor = try function(shader.entryPoint, in: library(shader.source))
        descriptor.colorAttachments[0].pixelFormat = .rgba16Float
        descriptor.options = reflectionOptions
        let state = try compiler.makeRenderPipelineState(descriptor: descriptor)
        return state.reflection?.fragmentBindings ?? []
    }

    /// Runs `pipeline` once over `threads` with `buffers` bound at their indices, and waits for it.
    func dispatch(
        _ pipeline: any MTLComputePipelineState,
        buffers: [Int: any MTLBuffer],
        threads: MTLSize,
        threadsPerThreadgroup: MTLSize
    ) throws {
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxBufferBindCount = (buffers.keys.max() ?? 0) + 1
        let table = try device.makeArgumentTable(descriptor: descriptor)
        for (index, buffer) in buffers {
            table.setAddress(buffer.gpuAddress, index: index)
        }
        guard let queue = device.makeMTL4CommandQueue(), let allocator = device.makeCommandAllocator(),
              let commandBuffer = device.makeCommandBuffer(), let event = device.makeSharedEvent()
        else { throw MetalError.resource }
        let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(Array(buffers.values))
        residency.commit()
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySet(residency)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw MetalError.resource }
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(table)
        encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: threadsPerThreadgroup)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()
        queue.commit([commandBuffer])
        queue.signalEvent(event, value: 1)
        guard event.wait(untilSignaledValue: 1, timeoutMS: 5000) else { throw MetalError.timedOut }
    }

    private var reflectionOptions: MTL4PipelineOptions {
        let options = MTL4PipelineOptions()
        options.shaderReflection = [.bindingInfo, .bufferTypeInfo]
        return options
    }

    private func function(_ name: String, in library: any MTLLibrary) -> MTL4LibraryFunctionDescriptor {
        let function = MTL4LibraryFunctionDescriptor()
        function.name = name
        function.library = library
        return function
    }
}

enum MetalError: Error {
    case noMetal4
    case missingShader(String)
    case resource
    case timedOut
}
