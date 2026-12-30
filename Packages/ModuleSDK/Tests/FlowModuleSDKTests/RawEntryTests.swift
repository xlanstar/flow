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

    /// A module built with FlowMetal4FilterNode_r1 has no window, whatever follows its struct.
    @Test func olderStructsReadAsWithoutAWindow() {
        var filter = FlowMetal4FilterNode.empty()
        (filter.frames_before, filter.frames_after, filter.passes_input_frames) = (7, 7, 1)
        #expect(filter.size == 64)
        filter.size = 48
        let read = FlowMetal4FilterNode(reading: &filter)
        #expect(read.frames_before == 0 && read.frames_after == 0 && read.passes_input_frames == 0)
    }

    /// The pass of a Flow without `frame.node.window`: of its struct, and of today's without a window.
    @Test(arguments: [40, 64] as [UInt32]) func passesWithoutAWindowHaveTheirInput(size: UInt32) {
        var flow = FlowMetal4FramePass.empty()
        if size == 40 { (flow.window_count, flow.position) = (1, 0.5) }
        flow.size = size
        let pass = Metal4FramePass(FlowMetal4FramePass(reading: &flow), window: .single)
        #expect(pass.position == 0 && pass.frame(0).index == 0 && pass.frame(0).planes.count == pass.input.count)
    }
}
