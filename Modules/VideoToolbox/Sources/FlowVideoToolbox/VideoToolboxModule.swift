public import FlowModuleAPI

/// Registers the VideoToolbox hardware decoder.
public final class VideoToolboxModule: FlowModule {
    public static let id = "dev.lanstar.flow.videotoolbox"
    public static let name = "VideoToolbox"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(VTVideoDecoderFactory())
        // Pays VideoToolbox's first-use cost while the app is still launching, not when the first file opens (PERF-02).
        Task(priority: .userInitiated) { @concurrent in VTVideoDecoderFactory.warmUp() }
    }

    @MainActor
    public func deactivate() {}
}
