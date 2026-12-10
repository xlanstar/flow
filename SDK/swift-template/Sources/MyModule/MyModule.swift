import FlowModuleSDK

/// The entry point: Flow calls it once, on the main thread.
@_cdecl("flow_module_v0")
public func flowModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
    FlowModuleSDK.entry(MyModuleModule.self, host: host, module: module, error: error)
}

final class MyModuleModule: FlowModule {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        // Register components here, e.g. `try components.register(MyVideoDecoderFactory(id: host.componentID("decoder")))`.
        host.log(.info, "activated")
    }
}
