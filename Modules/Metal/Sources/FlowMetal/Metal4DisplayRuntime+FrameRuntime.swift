public import FlowModuleAPI
public import Metal

/// Frame Graph segments of `Metal4FilterNode`s (docs/architecture/modules.md#metal), made by `Metal4FrameSegment`
/// on the display's device.
extension Metal4DisplayRuntime: FrameRuntime {
    public func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        Metal4FrameSegment.requirements(for: nodes)
    }

    public func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        try Metal4FrameSegment.make(nodes, input: input, maxHeldFrames: maxHeldFrames, device: context.device)
    }

    /// As the instance's, on `device`, without a runtime, whose shader library flow-module-conformance does not ship.
    public static func makeSegment(
        _ nodes: [any RenderNode],
        input: any FrameSource,
        maxHeldFrames: Int,
        device: any MTLDevice
    ) throws -> any FrameSource {
        try Metal4FrameSegment.make(nodes, input: input, maxHeldFrames: maxHeldFrames, device: device)
    }
}
