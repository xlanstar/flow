import FlowDiagnostics
public import FlowModuleAPI
import FlowPlayerAPI
import os

private let log = FlowLog.logger(module: "FlowEffects")

/// Display Graph nodes on the Metal 4 runtime: scalers and sharpening (docs/architecture/modules.md#effects).
public final class EffectsModule: FlowModule {
    public static let id = "dev.lanstar.flow.effects"
    public static let name = "Effects"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        let shaders = try EffectsShaders()
        // Preference order: `render.scale=auto` takes the first.
        for filter in ScalerFilter.allCases {
            // A scaler whose resources fail leaves the others.
            let node: ScalerNode
            do { node = try ScalerNode(filter, shaders: shaders) } catch {
                log.failure(.error, "\(filter.rawValue) unavailable", error)
                continue
            }
            try context.components.register(node)
        }
        try context.vocabulary.register(PropertyDescriptor(
            .renderSharpen,
            default: 0,
            savable: true,
            summary: "Sharpening after scaling, 0 (off) ... 100 (clamped)."
        ) { min(max($0, 0), 100) })
        try context.components.register(SharpenNode(shaders: shaders))
    }

    @MainActor
    public func deactivate() {}
}
