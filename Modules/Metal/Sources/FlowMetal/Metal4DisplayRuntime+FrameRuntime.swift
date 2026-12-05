public import FlowModuleAPI

/// Frame Graph segments of `Metal4FilterNode`s (docs/architecture/modules.md#metal), made by `Metal4FrameSegment`
/// with the display's shared context.
extension Metal4DisplayRuntime: FrameRuntime {
    public func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        Metal4FrameSegment.requirements(for: nodes)
    }

    public func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        try Metal4FrameSegment(nodes, input: input, maxHeldFrames: maxHeldFrames, context: context)
    }
}
