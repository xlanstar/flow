import FlowDiagnostics
import FlowModuleAPI
import FlowShaderABI
import Foundation
import Metal
import os
import Synchronization

/// Shared Metal state of the module: device, built-in shader library, and the pipeline cache (docs/architecture/rendering.md#displayruntime).
///
/// Created once per module activation and shared by the runtime and presenters.
final class Metal4Context: Sendable {
    /// A pipeline state to compile: its key, and for a sampler's pass the function `key.sampler` names, linked in.
    // @unchecked Sendable: the function descriptor is made by the node's `prepare` and only read afterwards.
    struct Kernel: @unchecked Sendable {
        let variant: KernelVariant
        let sampler: MTL4FunctionDescriptor?
    }

    private struct PipelineCache {
        var states: [KernelVariant: any MTLComputePipelineState] = [:]
        /// Compiles running off the cooperative pool, which the prewarm and preparations await instead of compiling the
        /// same key again.
        var compiling: [KernelVariant: Task<Void, Never>] = [:]
    }

    /// A node whose `prepare` succeeded on `device`; weak, so a node made later at a freed one's address is not taken
    /// for it.
    private struct PreparedNode {
        weak var node: AnyObject?
    }

    let device: any MTLDevice
    /// Pipeline states compiled, cached or not (`compilePipelineState(function:)` excluded).
    let compiledStates = Atomic<Int>(0)
    private let library: any MTLLibrary
    private let compiler: any MTL4Compiler
    private let pipelines = Mutex(PipelineCache())
    private let preparedNodes = Mutex<[ObjectIdentifier: PreparedNode]>([:])

    init() throws(MetalError) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw .unsupportedDevice }
        // Built at compile time by MetalLibraryPlugin; never compiled from source at run time (PERF-02).
        guard let url = Bundle.module.url(forResource: "FlowMetal", withExtension: "metallib"),
              let library = try? device.makeLibrary(URL: url) else { throw .missingShaderLibrary }
        guard let compiler = try? device.makeCompiler(descriptor: MTL4CompilerDescriptor()) else {
            throw .pipelineCreation("MTL4Compiler")
        }
        self.device = device
        self.library = library
        self.compiler = compiler
    }

    /// Any thread but Render. Cached pipeline state for `key`, compiled now, on the calling thread, if neither the
    /// prewarm nor a preparation (`preparePipelineStates`) has; `sampler`: the function `key.sampler` names, linked in.
    func pipelineState(for key: KernelVariant, sampler: MTL4FunctionDescriptor? = nil) throws(MetalError)
        -> any MTLComputePipelineState {
        if let state = cachedPipelineState(for: key) { return state }
        let descriptor = try makeDescriptor(key, sampler: sampler)
        do {
            let interval = FlowSignpost.beginControl(FlowSignpost.make, "pipeline state")
            defer { FlowSignpost.endControl(FlowSignpost.make, interval) }
            let state = try compiler.makeComputePipelineState(descriptor: descriptor)
            compiledStates.add(1, ordering: .relaxed)
            return cache(state, for: key)
        } catch {
            throw .pipelineCreation(String(describing: error))
        }
    }

    /// Builds every display pipeline the Minimal plan can need, off the caller's thread, so plan changes never compile.
    func prewarm() {
        Task(priority: .utility) { @concurrent [self] in
            await prewarmPipelines()
        }
    }

    /// Compiles `KernelVariant.prewarmed` concurrently (docs/architecture/rendering.md#displayruntime).
    func prewarmPipelines() async {
        await preparePipelineStates(KernelVariant.prewarmed.map { Kernel(variant: $0, sampler: nil) })
    }

    /// Compiles the states of `kernels` not cached, concurrently, and awaits them; joins compiles already running for
    /// the same key instead of compiling it again. Each compile blocks a GCD thread, not a cooperative one
    /// (`Metal4Compile`). A failure leaves the key uncached.
    func preparePipelineStates(_ kernels: [Kernel]) async {
        await withDiscardingTaskGroup { group in
            for kernel in kernels {
                guard let compile = compileIfNeeded(kernel) else { continue }
                group.addTask { await compile.value }
            }
        }
    }

    /// Whether every state of `keys` is cached.
    func hasPipelineStates(for keys: some Sequence<KernelVariant>) -> Bool {
        pipelines.withLock { cache in keys.allSatisfy { cache.states[$0] != nil } }
    }

    /// The pipeline state for `key` if compiled already; never compiles.
    func cachedPipelineState(for key: KernelVariant) -> (any MTLComputePipelineState)? {
        pipelines.withLock { $0.states[key] }
    }

    /// Whether `node`'s `prepare` succeeded on `device` (`didPrepare`).
    func isPrepared(_ node: any ShaderNode) -> Bool {
        preparedNodes.withLock { $0[ObjectIdentifier(node)]?.node === node }
    }

    /// `node`'s `prepare` succeeded on `device`.
    func didPrepare(_ node: any ShaderNode) {
        preparedNodes.withLock { nodes in
            guard nodes[ObjectIdentifier(node)]?.node !== node else { return }
            nodes = nodes.filter { $0.value.node != nil }
            nodes[ObjectIdentifier(node)] = PreparedNode(node: node)
        }
    }

    /// The compile of `kernel` running or started now; `nil` if its state is cached.
    private func compileIfNeeded(_ kernel: Kernel) -> Task<Void, Never>? {
        let key = kernel.variant
        return pipelines.withLock { cache in
            if cache.states[key] != nil { return nil }
            if let running = cache.compiling[key] { return running }
            let compile = Task { [self] in await compile(kernel) }
            cache.compiling[key] = compile
            return compile
        }
    }

    private func compile(_ kernel: Kernel) async {
        let key = kernel.variant
        let state = await Metal4Compile.run { [self] () -> (any MTLComputePipelineState)? in
            guard let descriptor = try? makeDescriptor(key, sampler: kernel.sampler) else { return nil }
            // Its own ID: the intervals overlap.
            let interval = FlowSignpost.beginControl(FlowSignpost.make, "pipeline state")
            defer { FlowSignpost.endControl(FlowSignpost.make, interval) }
            return try? compiler.makeComputePipelineState(descriptor: descriptor)
        }
        if state != nil { compiledStates.add(1, ordering: .relaxed) }
        pipelines.withLock { cache in
            cache.compiling[key] = nil
            if let state, cache.states[key] == nil { cache.states[key] = state }
        }
    }

    /// Keeps the first state compiled for `key`, as `pipelineState(for:)` and the background compiles can race, so
    /// every pipeline shares one state object.
    private func cache(_ state: any MTLComputePipelineState, for key: KernelVariant) -> any MTLComputePipelineState {
        pipelines.withLock { cache in
            if let existing = cache.states[key] { return existing }
            cache.states[key] = state
            return state
        }
    }

    /// Control plane. A pipeline state for kernel `name` of the module's library, compiled now and not cached.
    func compilePipelineState(function name: String) throws(MetalError) -> any MTLComputePipelineState {
        let function = MTL4LibraryFunctionDescriptor()
        function.name = name
        function.library = library
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = name
        descriptor.computeFunctionDescriptor = function
        do {
            return try compiler.makeComputePipelineState(descriptor: descriptor)
        } catch {
            throw .pipelineCreation(String(describing: error))
        }
    }

    private func makeDescriptor(_ key: KernelVariant, sampler: MTL4FunctionDescriptor?) throws(MetalError)
        -> MTL4ComputePipelineDescriptor {
        guard (key.sampler == nil) == (sampler == nil) else { throw .pipelineCreation("sampler \(key.sampler ?? "nil")") }
        let base = MTL4LibraryFunctionDescriptor()
        base.name = "flow_display"
        base.library = library
        let constants = MTLFunctionConstantValues()
        for constant in key.functionConstants {
            constant.set(in: constants)
        }
        let function = MTL4SpecializedFunctionDescriptor()
        function.functionDescriptor = base
        function.constantValues = constants

        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = "Flow display \(key)"
        descriptor.computeFunctionDescriptor = function
        if let sampler {
            let linking = MTL4StaticLinkingDescriptor()
            linking.privateFunctionDescriptors = [Self.linkedSampler(sampler)]
            descriptor.staticLinkingDescriptor = linking
        }
        return descriptor
    }
}

extension Metal4Context {
    /// A sampler node's `function` under `FLOW_SAMPLE_FUNCTION`, which the kernel's `[[visible]] flow_sample` resolves
    /// to. The name must sit on the descriptor that holds the constants: one wrapping another is not linked under it.
    static func linkedSampler(_ function: MTL4FunctionDescriptor) -> MTL4FunctionDescriptor {
        let linked: MTL4SpecializedFunctionDescriptor
        if let specialized = function.copy() as? MTL4SpecializedFunctionDescriptor {
            linked = specialized
        } else {
            linked = MTL4SpecializedFunctionDescriptor()
            linked.functionDescriptor = function
        }
        linked.specializedName = FLOW_SAMPLE_FUNCTION
        return linked
    }
}
