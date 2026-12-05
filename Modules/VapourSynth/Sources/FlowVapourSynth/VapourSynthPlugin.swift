import CVapourSynth
import Foundation

/// A plugin a VapourSynth core loads: built in, or autoloaded from the `plugins` folder beside the library and
/// `VAPOURSYNTH_EXTRA_PLUGIN_PATH`. The module's tab lists them; Flow does not install or remove plugins.
struct VapourSynthPlugin: Sendable, Equatable, Identifiable {
    /// Reverse-DNS, e.g. `com.vapoursynth.std`.
    let identifier: String
    /// What scripts call it by, e.g. `core.std`.
    let namespace: String
    let name: String
    /// `major.minor`, from `VS_MAKE_VERSION`.
    let version: String
    /// The file it was loaded from; empty for those built into the core.
    let path: String

    var id: String { identifier }

    /// The folder VapourSynth autoloads plugins from: `plugins` beside `installation`'s library.
    static func folder(of installation: VapourSynthInstallation) -> String {
        URL(filePath: installation.library).deletingLastPathComponent().appending(path: "plugins").path(percentEncoded: false)
    }

    /// Control plane, may block: loads VapourSynth, starting Python the first time, and creates a core, which loads every
    /// plugin; by namespace.
    static func list(_ installation: VapourSynthInstallation) throws -> [VapourSynthPlugin] {
        let api = try VapourSynthLibrary.load(installation).api
        guard let core = api.pointee.createCore(0) else { throw VapourSynthError.call("cannot create a VapourSynth core") }
        defer { api.pointee.freeCore(core) }
        var plugins: [VapourSynthPlugin] = []
        var plugin = api.pointee.getNextPlugin(nil, core)
        while let current = plugin {
            let version = Int(api.pointee.getPluginVersion(current))
            plugins.append(VapourSynthPlugin(
                identifier: string(api.pointee.getPluginID(current)),
                namespace: string(api.pointee.getPluginNamespace(current)),
                name: string(api.pointee.getPluginName(current)),
                version: "\(version >> 16).\(version & 0xFFFF)",
                path: string(api.pointee.getPluginPath(current))
            ))
            plugin = api.pointee.getNextPlugin(current, core)
        }
        return plugins.sorted { $0.namespace.localizedStandardCompare($1.namespace) == .orderedAscending }
    }

    private static func string(_ pointer: UnsafePointer<CChar>?) -> String {
        pointer.map { String(cString: $0) } ?? ""
    }
}
