public import FlowModuleAPI

/// Registers the dav1d `VideoDecoderFactory` for AV1 (docs/architecture/modules.md#dav1d).
public final class Dav1dModule: FlowModule {
    public static let id = "dev.lanstar.flow.dav1d"
    public static let name = "dav1d"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(Dav1dVideoDecoderFactory())
    }

    @MainActor
    public func deactivate() {}
}
