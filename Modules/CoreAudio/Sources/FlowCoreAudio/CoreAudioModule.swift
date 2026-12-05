public import FlowModuleAPI

/// Registers `ExclusiveOutputFactory`, the passthrough output (docs/architecture/audio.md#passthrough).
public final class CoreAudioModule: FlowModule {
    public static let id = "dev.lanstar.flow.coreaudio"
    public static let name = "Core Audio"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(ExclusiveOutputFactory(hardware: SystemAudioHardware(), claims: .shared))
    }

    /// Puts back every device an output still holds: unloading the module, and the last step of quitting.
    @MainActor
    public func deactivate() {
        ExclusiveClaims.shared.releaseAll()
    }
}
