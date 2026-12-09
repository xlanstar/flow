import FlowModuleABI
import FlowModuleSDK
import FlowModuleSDKTesting

/// Calls, through the raw vtables, the functions TestHost does not run yet, and logs whether each failed as expected.
final class UnsupportedABIModule: FlowModuleSDK.FlowModule {
    static let uses: Set<Capability> = []

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        let flow = host.vtable.pointee
        var path = FlowStr()
        var error = FlowError()
        error.size = UInt32(MemoryLayout<FlowError>.size)
        let resources = flow.resources_directory(flow.ctx, &path, &error)
        host.log(.info, "resources_directory: \(resources == FLOW_ERROR_FAILED ? "failed" : "\(resources)")")
        flow.error_clear(flow.ctx, &error)
        let registry = components.vtable
        var node = FlowDisplayNode()
        node.size = UInt32(MemoryLayout<FlowDisplayNode>.size)
        var info = FlowComponentInfo()
        info.size = UInt32(MemoryLayout<FlowComponentInfo>.size)
        let registered = "node".withCString { id in
            info.id = FlowStr(data: id, length: 4)
            return registry.register_display_node(registry.ctx, &info, &node, &error)
        }
        host.log(.info, "register_display_node: \(registered == FLOW_ERROR_INCOMPATIBLE ? "incompatible" : "\(registered)")")
        flow.error_clear(flow.ctx, &error)
    }
}

let unsupportedEntry: ModuleEntryPoint = { FlowModuleSDK.entry(UnsupportedABIModule.self, host: $0, module: $1, error: $2) }
