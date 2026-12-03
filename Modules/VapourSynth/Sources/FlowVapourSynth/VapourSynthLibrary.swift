import CVapourSynth
import Darwin
import FlowDiagnostics
import os
import Synchronization

/// VSScript and the core API of a VapourSynth install, loaded with `dlopen` and never unloaded: Python cannot be.
///
/// No environment variable is set: VSScript starts Python with the interpreter `vapoursynth.toml` names as its program
/// name, from which Python finds its venv and `site-packages`. `PYTHONHOME` and `PYTHONPATH` inherited from a terminal
/// still apply. Starting Python sets `LC_CTYPE` from the environment, which leaves it `C` for an app opened from
/// Finder, and no other category; it installs no signal handlers (`Py_InitializeEx(0)`). Loading ignores SIGPIPE, as mpv
/// does: plugins write to sockets without `SO_NOSIGPIPE`, e.g. SVP's svpflow2 to SVP Manager after it hung up.
// @unchecked Sendable: the API tables are immutable, and VapourSynth's functions may be called from any thread.
final class VapourSynthLibrary: @unchecked Sendable {
    let installation: VapourSynthInstallation
    let scriptAPI: UnsafePointer<VSSCRIPTAPI>
    let api: UnsafePointer<VSAPI>

    /// API versions Flow is written against: VSScript 4.1 and core 4.0, the oldest of API 4.
    static let scriptAPIVersion = Int32(VSSCRIPT_API_MAJOR << 16 | VSSCRIPT_API_MINOR)
    static let apiVersion = Int32(VAPOURSYNTH_API_MAJOR << 16 | VAPOURSYNTH_API_MINOR)

    /// The first library whose VSScript was started, and how that went; VSScript starts Python once per process.
    private static let loaded = Mutex<(library: String, result: Result<VapourSynthLibrary, VapourSynthUnavailable>)?>(nil)

    private init(installation: VapourSynthInstallation, scriptAPI: UnsafePointer<VSSCRIPTAPI>, api: UnsafePointer<VSAPI>) {
        self.installation = installation
        self.scriptAPI = scriptAPI
        self.api = api
    }

    /// The library the first `load` started, whether or not it succeeded; any other fails until Flow restarts.
    static var loadedLibrary: String? {
        loaded.withLock { $0?.library }
    }

    /// Control plane, may block: the first call starts Python (about 0.1–0.3 s). Later calls return the same library,
    /// or the same failure once Python was started; another install fails until Flow restarts.
    static func load(_ installation: VapourSynthInstallation) throws(VapourSynthUnavailable) -> VapourSynthLibrary {
        try loaded.withLock { loaded throws(VapourSynthUnavailable) in
            if let loaded {
                guard loaded.library == installation.library else { throw .anotherLibraryLoaded(loaded.library) }
                return try loaded.result.get()
            }
            signal(SIGPIPE, SIG_IGN)
            guard let handle = dlopen(installation.library, RTLD_LAZY | RTLD_LOCAL) else {
                throw .loadFailed(library: installation.library, reason: dlerror().map { String(cString: $0) } ?? "dlopen failed")
            }
            guard let entry = dlsym(handle, "getVSScriptAPI") else {
                throw .loadFailed(library: installation.library, reason: "no getVSScriptAPI")
            }
            let getScriptAPI = unsafeBitCast(entry, to: (@convention(c) (Int32) -> UnsafePointer<VSSCRIPTAPI>?).self)
            let result = Result { () throws(VapourSynthUnavailable) -> VapourSynthLibrary in
                guard let scriptAPI = getScriptAPI(scriptAPIVersion) else {
                    throw .initializationFailed(lastError(handle) ?? "getVSScriptAPI failed")
                }
                guard let api = scriptAPI.pointee.getVSAPI(apiVersion) else { throw .unsupportedVersion(required: apiVersion) }
                return VapourSynthLibrary(installation: installation, scriptAPI: scriptAPI, api: api)
            }
            loaded = (installation.library, result)
            if case .failure(let error) = result { vapourSynthLog.failure(.error, "VapourSynth unavailable", error) }
            return try result.get()
        }
    }

    /// `getVSScriptAPILastError`, which VSScript before R73 (API 4.3) lacks.
    private static func lastError(_ handle: UnsafeMutableRawPointer) -> String? {
        guard let entry = dlsym(handle, "getVSScriptAPILastError") else { return nil }
        let lastError = unsafeBitCast(entry, to: (@convention(c) () -> UnsafePointer<CChar>?).self)
        return lastError().map { String(cString: $0) }
    }
}

let vapourSynthLog = FlowLog.logger(module: "FlowVapourSynth")
