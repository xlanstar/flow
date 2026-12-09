import FlowMedia
import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Metal
import Synchronization

/// One pass of a user shader at one of its `//!HOOK`s, alone in its pass (docs/architecture/modules.md#usershaders):
/// `.glsl` and `.metal` alike, compiled before it is registered. `configure` evaluates `//!WHEN`, `//!WIDTH`, and
/// `//!HEIGHT` and keeps the uniform parameters of `render.user-shader-opts`, which `encode` writes each frame with the
/// frame constants and each binding's shift and multiplier.
// @unchecked Sendable: immutable but for atomics; Metal objects are used from one encoder at a time.
final class UserShaderNode: Metal4ShaderNode, @unchecked Sendable {
    /// Where a binding's texture comes from.
    enum Source: Equatable {
        /// `Metal4NodePass.input`: `HOOKED`, or the hooked stage by name.
        case input
        /// `Metal4NodePass.bindings[index]`.
        case bound(Int)
        /// A `//!TEXTURE` of the shader: `userTextures[index]`.
        case userTexture(Int)
        /// A `//!BUFFER` of the shader: `buffers[index]`.
        case buffer(Int)
    }

    /// Why `configure` leaves the node out.
    struct Skip: Error, CustomStringConvertible {
        let description: String
    }

    let descriptor: NodeDescriptor
    private let shader: UserShader
    private let pass: UserShaderPass
    private let stage: String
    private let sources: [Source]
    /// `//!OFFSET ALIGN`.
    private let aligns: Bool
    private let userTextures: [UserShaderResources.Texture]
    private let buffers: [any MTLBuffer]
    private let resources: UserShaderResources
    /// Binds a storage `//!TEXTURE` or `//!BUFFER` that other passes of the shader, or this one in other frames, also
    /// read and write.
    let bindsStorage: Bool
    let program: UserShaderProgram
    private let state: any MTLComputePipelineState
    private let table: any MTL4ArgumentTable
    private let sampler: any MTLSamplerState
    private let deviceID: UInt64
    /// `CONSTANT` and `DEFINE` values it was compiled with.
    let compiledValues: [String: Double]
    /// The uniform parameters in `program.layout.parameters` order.
    private let uniformParameters: [UserShaderParameter]
    /// Their values as the shader reads them (`Float` or 32-bit integer bits), from the last `configure`.
    private let parameterBits: UnsafeMutablePointer<Atomic<UInt32>>

    /// `id`: unique among the module's nodes; `userOrder`, `userShader`: the shader's place in `render.user-shaders` and
    /// its name there; `resources`: the shader's, on `state`'s device.
    init(
        id: String,
        userOrder: Int,
        userShader: String,
        shader: UserShader,
        pass: UserShaderPass,
        stage: String,
        compiledValues: [String: Double],
        program: UserShaderProgram,
        state: any MTLComputePipelineState,
        resources: UserShaderResources
    ) throws(UserShaderBuildError) {
        guard let hook = UserShaderStage.hook(stage) else { throw .unsupported("//!HOOK \(stage)") }
        let resolved = try Self.resolve(shader: shader, pass: pass, stage: stage, program: program, resources: resources)
        // mpv's SAVE of the hooked stage replaces it.
        let saved = pass.savedTexture.flatMap { UserShaderStage.isHooked($0, stage: stage) ? nil : UserShaderStage.texture($0) }
        descriptor = NodeDescriptor(
            id: id,
            placement: .display(hook),
            readsInput: resolved.sources.contains(.input),
            properties: [PropertyKey<PropertyObject>.renderUserShaderOpts.name],
            bindings: resolved.bound,
            savedTexture: saved,
            userOrder: userOrder,
            userShader: userShader
        )
        self.shader = shader
        self.pass = pass
        self.stage = stage
        sources = resolved.sources
        aligns = pass.offset == .align
        userTextures = resolved.userTextures
        buffers = resolved.buffers
        self.resources = resources
        bindsStorage = resolved.bindsStorage
        self.program = program
        self.state = state
        self.compiledValues = compiledValues
        deviceID = state.device.registryID
        (table, sampler) = try Self.makeTable(for: program, device: state.device)
        uniformParameters = program.layout.parameters.compactMap { name in shader.parameters.first { $0.name == name } }
        parameterBits = .allocate(capacity: uniformParameters.count)
        for (index, parameter) in uniformParameters.enumerated() {
            (parameterBits + index).initialize(to: Atomic(Self.bits(parameter.defaultValue, of: parameter.type)))
        }
    }

    /// Where a pass's bindings come from: the input, the graph, or the shader's own resources.
    private struct ResolvedBindings {
        /// One per binding of `UserShader.bindings(of:)`.
        var sources: [Source] = []
        /// `NodeDescriptor.bindings`.
        var bound: [DisplayTextureName] = []
        var userTextures: [UserShaderResources.Texture] = []
        var buffers: [any MTLBuffer] = []
        var bindsStorage = false
    }

    private static func resolve(
        shader: UserShader,
        pass: UserShaderPass,
        stage: String,
        program: UserShaderProgram,
        resources: UserShaderResources
    ) throws(UserShaderBuildError) -> ResolvedBindings {
        var resolved = ResolvedBindings()
        for (index, binding) in shader.bindings(of: pass).enumerated() {
            // What the kernel never reads needs no barrier.
            let used = program.textures[index] != nil || program.buffers[index] != nil
            switch binding {
            case .hooked:
                resolved.sources.append(.input)
            case .texture(let name) where UserShaderStage.isHooked(name, stage: stage):
                resolved.sources.append(.input)
            case .texture(let name):
                resolved.sources.append(.bound(resolved.bound.count))
                resolved.bound.append(UserShaderStage.texture(name))
            case .userTexture(let name):
                guard let texture = resources.textures[name] else { throw .unsupported("//!TEXTURE \(name)") }
                resolved.sources.append(.userTexture(resolved.userTextures.count))
                resolved.userTextures.append(texture)
                resolved.bindsStorage = resolved.bindsStorage || used && shader.textures.contains { $0.name == name && $0.isStorage }
            case .buffer(let name):
                guard let buffer = resources.buffers[name] else { throw .unsupported("//!BUFFER \(name)") }
                resolved.sources.append(.buffer(resolved.buffers.count))
                resolved.buffers.append(buffer)
                resolved.bindsStorage = resolved.bindsStorage || used && shader.buffers.contains { $0.name == name && $0.isStorage }
            }
        }
        // libplacebo's expressions read any texture's size: bind those the pass does not, for the graph to give their
        // sizes; the shader never samples them.
        let sized = Set(pass.references.compactMap { reference -> String? in
            switch reference {
            case .width(let name), .height(let name): name
            case .variable: nil
            }
        })
        for name in sized.sorted() where !UserShaderStage.isHooked(name, stage: stage) && name != "OUTPUT"
            && !shader.textures.contains(where: { $0.name == name }) && !resolved.bound.contains(UserShaderStage.texture(name)) {
            resolved.bound.append(UserShaderStage.texture(name))
        }
        return resolved
    }

    /// An argument table with room for `program`'s bindings, and the sampler of hook and namespace textures.
    private static func makeTable(
        for program: UserShaderProgram,
        device: any MTLDevice
    ) throws(UserShaderBuildError) -> (any MTL4ArgumentTable, any MTLSamplerState) {
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        let textureIndices = program.textures.compactMap { $0?.texture } + [program.output]
        tableDescriptor.maxTextureBindCount = (textureIndices.max() ?? 0) + 1
        tableDescriptor.maxSamplerStateBindCount = (program.textures.compactMap { $0?.sampler }.max() ?? -1) + 1
        tableDescriptor.maxBufferBindCount = ([program.uniformBuffer] + program.buffers).compactMap(\.self).map { $0 + 1 }.max() ?? 0
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        samplerDescriptor.supportArgumentBuffers = true
        guard let table = try? device.makeArgumentTable(descriptor: tableDescriptor),
              let sampler = device.makeSamplerState(descriptor: samplerDescriptor)
        else { throw .noDevice }
        return (table, sampler)
    }

    deinit {
        parameterBits.deinitialize(count: uniformParameters.count)
        parameterBits.deallocate()
    }

    func setQuality(_ level: Int) {}

    var residencySet: (any MTLResidencySet)? { resources.residencySet }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        let options = context.properties[PropertyKey<PropertyObject>.renderUserShaderOpts.name].flatMap(PropertyObject.init(propertyValue:))
        var values = compiledValues
        for parameter in uniformParameters {
            values[parameter.name] = parameter.value(options?[parameter.name])
        }
        let resolve = { (reference: UserShaderExpression.Reference) -> Double? in
            switch reference {
            case .width(let name): self.size(of: name, input: input, context: context).map { Double($0.width) }
            case .height(let name): self.size(of: name, input: input, context: context).map { Double($0.height) }
            case .variable(let name): self.shader.variable(name, parameterValues: values)
            }
        }
        let size: (width: Int, height: Int)
        do {
            guard try pass.isEnabled(resolve) else { throw Skip(description: "//!WHEN is 0") }
            size = try pass.outputSize(resolve)
        } catch let error as UserShaderExpressionError {
            throw Skip(description: "\(error)")
        }
        // As libplacebo's: the output sits where the input does, moved by a fixed OFFSET's output pixels, or with ALIGN
        // where the source does; a texture saved under another name sits where the source does.
        let offset = switch pass.offset {
        case _ where descriptor.savedTexture != nil, .align: SIMD2<Double>.zero
        case .fixed(let x, let y): input.transform.offset - SIMD2(x / Double(size.width), y / Double(size.height))
        }
        for (index, parameter) in uniformParameters.enumerated() {
            parameterBits[index].store(Self.bits(values[parameter.name] ?? parameter.defaultValue, of: parameter.type), ordering: .relaxed)
        }
        return NodeTextures(output: NodeSpec(
            texture: TextureSpec(size: PixelSize(width: size.width, height: size.height), pixelFormat: .rgba16Float),
            transform: TextureTransform(offset: offset)
        ))
    }

    /// Its pipeline state belongs to the device it was compiled on.
    func prepare(device: any MTLDevice) throws {
        guard device.registryID == deviceID else { throw UserShaderBuildError.noDevice }
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        let uniforms = pass.uniforms
        let layout = program.layout
        pass.storeFrameInfo(at: uniforms)
        for index in sources.indices {
            let texture: any MTLTexture, transform: TextureTransform, multiplier: Float
            switch sources[index] {
            case .input:
                (texture, transform, multiplier) = (pass.input, pass.inputTransform, pass.inputMultiplier)
            case .bound(let binding):
                let bound = pass.bindings[binding]
                (texture, transform, multiplier) = (bound.texture, bound.transform, bound.multiplier)
            case .userTexture(let userTexture):
                // Sampled with its own sampler, or loaded and stored, at the shader's coordinates: no shift or multiplier.
                guard let slot = program.textures[index] else { continue }
                let own = userTextures[userTexture]
                table.setTexture(own.texture.gpuResourceID, index: slot.texture)
                if let samplerIndex = slot.sampler, let sampler = own.sampler { table.setSamplerState(sampler.gpuResourceID, index: samplerIndex) }
                continue
            case .buffer(let buffer):
                if let slot = program.buffers[index] { table.setAddress(buffers[buffer].gpuAddress, index: slot) }
                continue
            }
            // libplacebo maps each texture's whole picture onto the output's, whatever their offsets; ALIGN aligns
            // the output with the source, so positions add where each texture's samples sit.
            let shift = aligns ? -SIMD2<Float>(transform.offset) : .zero
            uniforms.storeBytes(of: shift, toByteOffset: layout.shiftOffset(index), as: SIMD2<Float>.self)
            uniforms.storeBytes(of: multiplier, toByteOffset: layout.multiplierOffset(index), as: Float.self)
            guard let slot = program.textures[index] else { continue }
            table.setTexture(texture.gpuResourceID, index: slot.texture)
            if let samplerIndex = slot.sampler { table.setSamplerState(sampler.gpuResourceID, index: samplerIndex) }
        }
        for index in uniformParameters.indices {
            uniforms.storeBytes(of: parameterBits[index].load(ordering: .relaxed), toByteOffset: layout.parameterOffset(index), as: UInt32.self)
        }
        if let buffer = program.uniformBuffer { table.setAddress(pass.uniformAddress, index: buffer) }
        let output = pass.output
        table.setTexture(output.gpuResourceID, index: program.output)
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        // The runtime orders passes by the plan's textures only; storage of the shader's own may be written by a pass
        // before this one in the frame (docs/architecture/rendering.md#displayruntime).
        if bindsStorage {
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
        }
        if let compute = program.compute {
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(
                    width: (output.width + compute.blockWidth - 1) / compute.blockWidth,
                    height: (output.height + compute.blockHeight - 1) / compute.blockHeight,
                    depth: 1
                ),
                threadsPerThreadgroup: MTLSize(width: compute.threadsWidth, height: compute.threadsHeight, depth: 1)
            )
        } else {
            let threads = UserShaderPassContext.fragmentThreads
            encoder.dispatchThreads(
                threadsPerGrid: MTLSize(width: output.width, height: output.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: threads.width, height: threads.height, depth: 1)
            )
        }
    }

    /// The size of texture `name` as `//!WIDTH`, `//!HEIGHT`, and `//!WHEN` read it: the input for the hooked stage,
    /// the video in the output for `OUTPUT`, a `//!TEXTURE`'s, else one the graph bound; `nil` for one it did not.
    private func size(of name: String, input: NodeSpec, context: NodeContext) -> PixelSize? {
        if UserShaderStage.isHooked(name, stage: stage) { return input.texture.size }
        if name == "OUTPUT" { return context.scaledSize }
        if let texture = shader.textures.first(where: { $0.name == name }) {
            return PixelSize(width: texture.size[0], height: texture.size.count > 1 ? texture.size[1] : 1)
        }
        return context.bindings[UserShaderStage.texture(name)]?.texture.size
    }

    private static func bits(_ value: Double, of type: UserShaderParameter.ValueType) -> UInt32 {
        switch type {
        case .float: Float(value).bitPattern
        case .int: UInt32(bitPattern: Int32(clamping: Int(value)))
        case .uint: UInt32(clamping: Int(value))
        }
    }
}
