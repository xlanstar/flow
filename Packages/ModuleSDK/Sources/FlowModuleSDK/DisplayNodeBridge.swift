import FlowModuleABI
import Metal

extension ComponentRegistry {
    /// Needs `.displayNode` and `.displayNodeMetal4`. Flow keeps the node until the module is deactivated, every
    /// pipeline that ran it is released, and the GPU finished every frame that ran it.
    public func register(_ node: some Metal4ShaderNode) throws(ModuleError) {
        guard let function = vtable.register_display_node else { throw ModuleError(.incompatible, "Flow cannot register display nodes") }
        try ShaderNodeBridge.pass(node, host: host, passesState: passesState) { id, node, error in
            var info = FlowComponentInfo.empty()
            info.id = id
            return function(vtable.ctx, &info, node, error)
        }
    }
}

/// A node as the FlowDisplayNode Flow calls; `ctx` holds it until `destroy`.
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
    func prepare(device: any MTLDevice) throws { preconditionFailure("abstract") }
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) { preconditionFailure("abstract") }
    func residencySet() -> (any MTLResidencySet)? { preconditionFailure("abstract") }
    var shaderNode: any Metal4ShaderNode { preconditionFailure("abstract") }

    /// Passes `node` to Flow through `function`, `register_display_node` or `FlowNodeSink.add_display_node`, which take
    /// its id and copy it; on an error the module keeps it, so its bridge goes here. `parameters` are its type's.
    static func pass(
        _ node: some Metal4ShaderNode,
        host: ModuleHost,
        passesState: Bool,
        parameters: [NodeParameter] = [],
        to function: (FlowStr, UnsafePointer<FlowDisplayNode>, UnsafeMutablePointer<FlowError>) -> Int32
    ) throws(ModuleError) {
        let descriptor = node.descriptor
        guard descriptor.hook.abiName != nil else { throw ModuleError(.failed, "Flow runs no nodes at the hook of \(descriptor.id)") }
        var flow = vtable(node, host: host, passesState: passesState, parameters: parameters)
        let arena = ABIArena()
        defer { withExtendedLifetime(arena) {} }
        let id = arena.str(descriptor.id)
        flow.runtime = arena.str(FLOW_RUNTIME_METAL4)
        flow.descriptor = arena.str(descriptor.abiJSON)
        do {
            try withUnsafePointer(to: metal4) { metal4 throws(ModuleError) in
                flow.runtime_interface = UnsafeRawPointer(metal4)
                try host.check { function(id, &flow, $0) }
            }
        } catch {
            flow.destroy?(flow.ctx)
            throw error
        }
    }

    /// The node's FlowDisplayNode, without the `runtime`, `descriptor`, and `runtime_interface` that are read only at
    /// registration.
    static func vtable(_ node: some Metal4ShaderNode, host: ModuleHost, passesState: Bool, parameters: [NodeParameter]) -> FlowDisplayNode {
        var flow = FlowDisplayNode.empty()
        let bridge = TypedMetal4ShaderNodeBridge(node, host: host, passesState: passesState, parameters: parameters) as ShaderNodeBridge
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
        if node.descriptor.qualityLevels > 1 {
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
}

private final class TypedMetal4ShaderNodeBridge<Node: Metal4ShaderNode>: ShaderNodeBridge {
    let node: Node

    init(_ node: Node, host: ModuleHost, passesState: Bool, parameters: [NodeParameter]) {
        self.node = node
        super.init(host: host, passesState: passesState, parameters: parameters)
    }

    override func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        try node.configure(input: input, context: context)
    }

    override func setQuality(_ level: Int) { node.setQuality(level) }
    override func prepare(device: any MTLDevice) throws { try node.prepare(device: device) }
    override func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) { node.encode(encoder, pass: pass) }
    override func residencySet() -> (any MTLResidencySet)? { node.residencySet }
    override var shaderNode: any Metal4ShaderNode { node }
}
