public import FlowModuleAPI

/// Registers the Metal 4 runtime, for the Display Graph, thumbnails, and the Frame Graph, and `MetalLayerPresenterFactory`
/// (docs/architecture/modules.md#metal).
public final class MetalModule: FlowModule {
    public static let id = "dev.lanstar.flow.metal"
    public static let name = "Metal"

    /// Set while active.
    private(set) var runtime: Metal4DisplayRuntime?

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        let metal = try Metal4Context()
        metal.prewarm()
        let runtime = Metal4DisplayRuntime(context: metal)
        try context.components.register(runtime)
        try context.components.register(MetalLayerPresenterFactory())
        self.runtime = runtime
    }

    @MainActor
    public func deactivate() {
        runtime = nil
    }
}
