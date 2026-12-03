public import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import SwiftUI

/// Runs the user's VapourSynth scripts as Frame Graph nodes (docs/architecture/modules.md#vapoursynth), with the
/// VapourSynth the user installed with Homebrew.
public final class VapourSynthModule: FlowModule {
    public static let id = "dev.lanstar.flow.vapoursynth"
    public static let name = "VapourSynth"

    private let locate: VapourSynthModel.Locate
    private let loadedLibrary: VapourSynthModel.LoadedLibrary
    private let svp: SVPSetup
    /// While active.
    private(set) var model: VapourSynthModel?

    public convenience init() {
        self.init(
            locate: { path throws(VapourSynthUnavailable) in try VapourSynthLocator(libraryPath: path).locate() },
            loadedLibrary: { VapourSynthLibrary.loadedLibrary },
            svp: .installed
        )
    }

    /// `locate` finds the install at a `vapoursynth.path`, `nil` for Homebrew's; tests pass their own, a
    /// `loadedLibrary` independent of the VapourSynth other tests load, and no SVP, so they open no socket.
    init(
        locate: @escaping VapourSynthModel.Locate,
        loadedLibrary: @escaping VapourSynthModel.LoadedLibrary,
        svp: SVPSetup = .none
    ) {
        self.locate = locate
        self.loadedLibrary = loadedLibrary
        self.svp = svp
    }

    /// Touches no disk and loads nothing: the search runs in the background, and the runtime and node type are
    /// registered once it finds VapourSynth and its Python (PERF-02).
    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.vocabulary.register(PropertyDescriptor(
            .vapourSynthPath,
            default: "",
            savable: true,
            summary: "VapourSynth's libvsscript.dylib; empty searches Homebrew."
        ))
        let storage: (any ModuleStorage)?
        do { storage = try context.storage } catch .unavailable { storage = nil }
        let model = VapourSynthModel(
            components: context.components, scripts: VapourSynthScripts(storage: storage), locate: locate, loadedLibrary: loadedLibrary,
            svp: svp
        )
        self.model = model
        do {
            let ui = try context.ui
            try ui.register(.tab, name: "settings", title: Self.name) { VapourSynthSettingsView(model: model) }
            // The Processing page's Import… for an entry's script; the frontend refreshes render.node-types after it.
            try ui.register(NodeFileImporter(nodeType: VapourSynthScriptType.typeID, parameter: VapourSynthScriptType.scriptParameter) {
                try model.importScript(from: $0)
            })
        } catch .unavailable {
            // No frontend, e.g. Benchmarks.
        }
        model.start(player: context.player)
    }

    @MainActor
    public func deactivate() {
        model?.stop()
        model = nil
    }
}
