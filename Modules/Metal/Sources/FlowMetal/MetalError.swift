import FlowModuleAPI

/// Errors from `FlowMetal` setup, thrown on the control plane, and from drawing images.
@_spi(Benchmark) public enum MetalError: Error, Sendable, Equatable {
    /// No Metal device, or it lacks what the runtime needs.
    case unsupportedDevice
    /// `FlowMetal.metallib` is missing from the bundle.
    case missingShaderLibrary
    case commandQueueCreation
    /// Metal made no command encoder.
    case encoderCreation
    /// An offscreen IOSurface, its texture, or their residency set could not be created.
    case surfaceCreation
    /// `Metal4DisplayRuntime` does not accept the presenter (not a `FlowMetal` presenter).
    case unsupportedPresenter
    /// The surface is not one the factory handles (`MetalVideoView`, `OffscreenSurface`).
    case unsupportedSurface
    /// The plan needs steps this runtime does not implement yet.
    case unsupportedPlan(String)
    /// A Frame Graph segment cannot run: a node not a `Metal4FilterNode`, a layout its node does not read, a window or
    /// frame rate it cannot give, or an input frame not of the input's spec.
    case unsupportedSegment(String)
    case pipelineCreation(String)
    /// The GPU did not finish an image in time.
    case timedOut
    /// The GPU reported an error for a command buffer.
    case gpuFailed(String)
}
