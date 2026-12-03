public import FlowModuleAPI

/// Registers the libass `SubtitleRendererFactory` for ASS events (docs/architecture/modules.md#libass).
public final class LibassModule: FlowModule {
    public static let id = "dev.lanstar.flow.libass"
    public static let name = "libass"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(LibassRendererFactory())
    }

    @MainActor
    public func deactivate() {}
}
