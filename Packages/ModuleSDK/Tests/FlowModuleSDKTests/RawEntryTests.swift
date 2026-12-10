import FlowModuleABI
import FlowModuleSDK
import FlowModuleSDKTesting
import Testing

/// Modules written against flow_module.h alone, through `TestHost(moduleID:entry:)`.
@MainActor
struct RawEntryTests {
    /// A struct registered with `size` 0 is refused with how to fix it.
    @Test func registeringAStructWithoutSizeFails() throws {
        let host = try TestHost(moduleID: sampleModuleID, entry: { _, module, _ in
            guard let module = module?.assumingMemoryBound(to: FlowModuleABI.FlowModule.self) else { return FLOW_ERROR_FAILED }
            module.pointee.activate = { _, registry, error in
                guard let registry else { return FLOW_ERROR_FAILED }
                var info = FlowComponentInfo.empty()
                var factory = FlowMediaSourceFactory()
                return registry.pointee.register_media_source(registry.pointee.ctx, &info, &factory, error)
            }
            return FLOW_OK
        })
        #expect(throws: ModuleError(.failed, "FlowMediaSourceFactory.size is 0; set it to sizeof(FlowMediaSourceFactory)")) {
            try host.activate()
        }
    }
}
