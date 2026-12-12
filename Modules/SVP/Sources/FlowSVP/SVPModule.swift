public import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// Lets SVP Manager interpolate frames in Flow as in mpv (docs/architecture/modules.md#svp): mpv's IPC socket and the
/// node type of the script SVP chooses, run by FlowVapourSynth's `VSRuntime`.
public final class SVPModule: FlowModule {
    public static let id = "dev.lanstar.flow.svp"
    public static let name = "SVP"

    private let setup: SVPSetup
    /// While active with SVP installed.
    private(set) var model: SVPModel?

    public convenience init() {
        self.init(setup: .installed)
    }

    /// Tests pass SVP as installed or not, and their own scripts folder and socket paths.
    init(setup: SVPSetup) {
        self.setup = setup
    }

    /// Without SVP, registers nothing, not even its tab. With it, waits for VapourSynth's node type.
    @MainActor
    public func activate(_ context: ModuleContext) throws {
        guard setup.isInstalled() else { return }
        let model = SVPModel(components: context.components, player: context.player, setup: setup)
        self.model = model
        do {
            let ui = try context.ui
            try ui.register(.tab, name: "settings", title: Self.name) { SVPSettingsView(model: model) }
        } catch .unavailable {
            // No frontend, e.g. Benchmarks.
        }
        model.start()
    }

    @MainActor
    public func deactivate() {
        model?.stop()
        model = nil
    }
}
