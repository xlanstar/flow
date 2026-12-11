import FlowModuleABI
import Foundation
import Metal

extension ComponentRegistry {
    /// Needs `.displayNode` and `.displayNodeMetal4`. Flow keeps the node until the module is deactivated, every
    /// pipeline that ran it is released, and the GPU finished every frame that ran it.
    public func register(_ node: some Metal4ShaderNode) throws(ModuleError) {
        try registerDisplayNode(node)
    }

    /// Needs `.displayNode` and `.displaySamplerMetal4`; kept as a `Metal4ShaderNode`.
    public func register(_ node: some Metal4SamplerNode) throws(ModuleError) {
        try registerDisplayNode(node)
    }

    private func registerDisplayNode(_ node: any ShaderNode) throws(ModuleError) {
        guard let function = vtable.register_display_node else { throw ModuleError(.incompatible, "Flow cannot register display nodes") }
        try ShaderNodeBridge.pass(node, host: host, passesState: passesState) { id, node, error in
            var info = FlowComponentInfo.empty()
            info.id = id
            return function(vtable.ctx, &info, node, error)
        }
    }
}

/// A node as the FlowDisplayNode Flow calls; `ctx` holds it until `destroy`. Each subclass implements the functions of
/// its runtime interface.
class ShaderNodeBridge {
    let host: ModuleHost
    /// Both sides list `.displayNodeState`.
    let passesState: Bool
    /// Of the type that made the node; empty for a registered one.
    let parameters: [NodeParameter]

    init(host: ModuleHost, passesState: Bool, parameters: [NodeParameter]) {
        self.host = host
        self.passesState = passesState
        self.parameters = parameters
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { preconditionFailure("abstract") }
    func setQuality(_ level: Int) { preconditionFailure("abstract") }
    func residencySet() -> (any MTLResidencySet)? { preconditionFailure("abstract") }
    var node: any ShaderNode { preconditionFailure("abstract") }
    // FlowMetal4Node
    func prepare(device: any MTLDevice) throws { preconditionFailure("abstract") }
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) { preconditionFailure("abstract") }
    // FlowMetal4Sampler
    func prepareSampler(device: any MTLDevice, into function: UnsafeMutablePointer<FlowMetal4SamplerFunction>) throws {
        preconditionFailure("abstract")
    }

    func encode(_ pass: Metal4SamplerPass) { preconditionFailure("abstract") }

    /// Passes `node`, a `Metal4ShaderNode` or a `Metal4SamplerNode`, to Flow through `function`, `register_display_node`
    /// or `FlowNodeSink.add_display_node`, which take its id and copy it; on an error the module keeps it, so its bridge
    /// goes here. `parameters` are its type's.
    static func pass(
        _ node: any ShaderNode,
        host: ModuleHost,
        passesState: Bool,
        parameters: [NodeParameter] = [],
        to function: (FlowStr, UnsafePointer<FlowDisplayNode>, UnsafeMutablePointer<FlowError>) -> Int32
    ) throws(ModuleError) {
        let descriptor = node.descriptor
        guard descriptor.hook.abiName != nil else { throw ModuleError(.failed, "Flow runs no nodes at the hook of \(descriptor.id)") }
        let arena = ABIArena()
        defer { withExtendedLifetime(arena) {} }
        let bridge: ShaderNodeBridge
        let interface: UnsafeRawPointer
        let isSampler: Bool
        if let shader = node as? any Metal4ShaderNode {
            bridge = shaderBridge(shader, host: host, passesState: passesState, parameters: parameters)
            (interface, isSampler) = (UnsafeRawPointer(arena.copy(metal4)), false)
        } else if let sampler = node as? any Metal4SamplerNode {
            bridge = samplerBridge(sampler, host: host, passesState: passesState, parameters: parameters)
            (interface, isSampler) = (UnsafeRawPointer(arena.copy(samplerInterface)), true)
        } else {
            throw ModuleError(.failed, "\(descriptor.id) is neither a Metal4ShaderNode nor a Metal4SamplerNode")
        }
        var flow = vtable(bridge, qualityLevels: descriptor.qualityLevels)
        let id = arena.str(descriptor.id)
        flow.runtime = arena.str(FLOW_RUNTIME_METAL4)
        flow.descriptor = arena.str(descriptor.abiJSON(isSampler: isSampler))
        flow.runtime_interface = interface
        do {
            try host.check { function(id, &flow, $0) }
        } catch {
            flow.destroy?(flow.ctx)
            throw error
        }
    }

    private static func shaderBridge(_ node: some Metal4ShaderNode, host: ModuleHost, passesState: Bool, parameters: [NodeParameter])
        -> ShaderNodeBridge {
        Metal4ShaderNodeBridge(node, host: host, passesState: passesState, parameters: parameters)
    }

    private static func samplerBridge(_ node: some Metal4SamplerNode, host: ModuleHost, passesState: Bool, parameters: [NodeParameter])
        -> ShaderNodeBridge {
        Metal4SamplerNodeBridge(node, host: host, passesState: passesState, parameters: parameters)
    }

    /// The node's FlowDisplayNode, without the `runtime`, `descriptor`, and `runtime_interface` that are read only at
    /// registration.
    static func vtable(_ bridge: ShaderNodeBridge, qualityLevels: Int) -> FlowDisplayNode {
        var flow = FlowDisplayNode.empty()
        flow.ctx = Unmanaged.passRetained(bridge).toOpaque()
        flow.configure = { ctx, input, context, textures, failure in
            let bridge = contextObject(ctx, as: ShaderNodeBridge.self)
            do {
                guard let input, let textures else { throw ModuleError(.failed, "no input or textures") }
                var context = try NodeContext(json: context.string)
                context.arguments = bridge.parameters.typed(context.arguments)
                try bridge.configure(input: NodeSpec(FlowNodeSpec(reading: input)), context: context)
                    .write(to: textures, passesState: bridge.passesState)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        if qualityLevels > 1 {
            flow.set_quality = { ctx, level in contextObject(ctx, as: ShaderNodeBridge.self).setQuality(Int(level)) }
        }
        flow.destroy = releaseContext
        return flow
    }

    /// FlowDisplayNode.runtime_interface of every node, which Flow copies at registration.
    static let metal4: FlowMetal4Node = {
        var flow = FlowMetal4Node.empty()
        flow.prepare = { ctx, device, failure in
            let bridge = contextObject(ctx, as: ShaderNodeBridge.self)
            do {
                guard let device else { throw ModuleError(.failed, "no device") }
                try bridge.prepare(device: device)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.encode = { ctx, encoder, pass in
            guard let encoder, let pass else { return }
            contextObject(ctx, as: ShaderNodeBridge.self).encode(encoder, pass: Metal4NodePass(FlowMetal4NodePass(reading: pass)))
        }
        flow.residency_set = { ctx in contextObject(ctx, as: ShaderNodeBridge.self).residencySet() }
        return flow
    }()

    /// FlowDisplayNode.runtime_interface of every sampler, which Flow copies at registration.
    static let samplerInterface: FlowMetal4Sampler = {
        var flow = FlowMetal4Sampler.empty()
        flow.prepare = { ctx, device, function, failure in
            let bridge = contextObject(ctx, as: ShaderNodeBridge.self)
            do {
                guard let device, let function else { throw ModuleError(.failed, "no device or function") }
                try bridge.prepareSampler(device: device, into: function)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.encode = { ctx, uniforms, length, headroom, state in
            guard let uniforms else { return }
            let pass = Metal4SamplerPass(uniforms: uniforms, uniformLength: Int(length), headroom: headroom, state: state)
            contextObject(ctx, as: ShaderNodeBridge.self).encode(pass)
        }
        flow.residency_set = { ctx in contextObject(ctx, as: ShaderNodeBridge.self).residencySet() }
        return flow
    }()
}

private final class Metal4ShaderNodeBridge<Node: Metal4ShaderNode>: ShaderNodeBridge {
    let typed: Node

    init(_ node: Node, host: ModuleHost, passesState: Bool, parameters: [NodeParameter]) {
        typed = node
        super.init(host: host, passesState: passesState, parameters: parameters)
    }

    override func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        try typed.configure(input: input, context: context)
    }

    override func setQuality(_ level: Int) { typed.setQuality(level) }
    override func prepare(device: any MTLDevice) throws { try typed.prepare(device: device) }
    override func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) { typed.encode(encoder, pass: pass) }
    override func residencySet() -> (any MTLResidencySet)? { typed.residencySet }
    override var node: any ShaderNode { typed }
}

private final class Metal4SamplerNodeBridge<Node: Metal4SamplerNode>: ShaderNodeBridge {
    let typed: Node
    /// Each function `prepare` gave, with its name, which the ABI keeps valid until `destroy`; under `lock`, as `prepare`
    /// may run on several threads at once.
    private var functions: [(function: Metal4SamplerFunction, name: FlowStr)] = []
    private let names = ABIArena()
    private let lock = NSLock()

    init(_ node: Node, host: ModuleHost, passesState: Bool, parameters: [NodeParameter]) {
        typed = node
        super.init(host: host, passesState: passesState, parameters: parameters)
    }

    override func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        try typed.configure(input: input, context: context)
    }

    override func setQuality(_ level: Int) { typed.setQuality(level) }

    override func prepareSampler(device: any MTLDevice, into pointer: UnsafeMutablePointer<FlowMetal4SamplerFunction>) throws {
        let function = try typed.prepare(device: device)
        let name = lock.withLock {
            if let kept = functions.first(where: { $0.function.isSame(as: function) }) { return kept.name }
            let name = names.str(function.name)
            functions.append((function, name))
            return name
        }
        var flow = FlowMetal4SamplerFunction(reading: pointer)
        flow.library = .passUnretained(function.library)
        flow.name = name
        flow.constants = function.constants.map { .passUnretained($0) }
        flow.write(to: pointer)
    }

    override func encode(_ pass: Metal4SamplerPass) { typed.encode(pass) }
    override func residencySet() -> (any MTLResidencySet)? { typed.residencySet }
    override var node: any ShaderNode { typed }
}

extension Metal4SamplerFunction {
    /// The same objects and name: what the bridge keeps once.
    fileprivate func isSame(as other: Self) -> Bool {
        library === other.library && name == other.name && constants === other.constants
    }
}
