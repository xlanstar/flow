import FlowAVAudio
import FlowCoreAudio
import FlowDav1d
import FlowEffects
import FlowExternal
import FlowFFmpeg
import FlowFile
import FlowLibass
import FlowMetal
import FlowModuleAPI
public import FlowModuleHost
import FlowNetwork
import FlowSVP
import FlowUserShaders
import FlowVapourSynth
import FlowVideoToolbox
import Foundation

/// The modules Flow ships, in preference order (docs/architecture/modules.md#module-model). `FlowPlayer()` activates them;
/// Benchmarks pick from them.
///
/// The only place that names implementations. To replace one, change its line and import here
/// and the package dependency in `Package.swift`.
@_spi(Benchmark) public enum FlowModules {
    /// Every module Flow ships; Benchmarks' Minimal scenarios pick the ones playback needs by name.
    public static let all: [ModuleEntry] = [
        ModuleEntry(FileModule.self),
        ModuleEntry(NetworkModule.self),
        ModuleEntry(FFmpegModule.self),
        ModuleEntry(VideoToolboxModule.self),
        ModuleEntry(Dav1dModule.self),
        ModuleEntry(AVAudioModule.self),
        // After AVAudio: decoded audio goes to the first output that opens; this one takes only passthrough bursts.
        ModuleEntry(CoreAudioModule.self),
        ModuleEntry(MetalModule.self),
        ModuleEntry(EffectsModule.self),
        ModuleEntry(UserShadersModule.self),
        ModuleEntry(LibassModule.self),
        ModuleEntry(VapourSynthModule.self),
        // After VapourSynth: runs its scripts with VapourSynth's runtime.
        ModuleEntry(SVPModule.self),
    ]

    /// Third-party modules: `<id>/receipt.json` and `<id>/<version>/` (docs/settings.md#locations).
    static let installedDirectory = URL.applicationSupportDirectory.appending(
        path: "dev.lanstar.flow/Installed Modules",
        directoryHint: .isDirectory
    )

    /// Modules from outside the app that `FlowPlayer` adds (docs/architecture/modules.md#external-modules): the active version of
    /// each one installed, then the bundles `--module <dir>` names for this run, which replace an installed one with the
    /// same id. Reads only their manifests.
    static func external(arguments: [String] = CommandLine.arguments, installedIn directory: URL = installedDirectory) -> [ExternalModule] {
        InstalledModules(directory: directory).modules(development: developmentModules(in: arguments))
    }

    /// The module whose loading the last run did not finish, i.e. the one that crashed Flow; asked once per launch.
    static func takeInterruptedLoad(installedIn directory: URL = installedDirectory) -> String? {
        InstalledModules(directory: directory).takeInterruptedLoad()
    }

    /// Records this launch until `FlowPlayer` ends it; the launches in a row before it that crashed soon after starting
    /// (docs/architecture/modules.md#recovery).
    static func beginLaunch(installedIn directory: URL = installedDirectory) -> Int {
        InstalledModules(directory: directory).beginLaunch()
    }

    /// Each `--module <dir>`; a relative `dir` is from the working directory.
    static func developmentModules(in arguments: [String]) -> [URL] {
        zip(arguments, arguments.dropFirst()).compactMap { option, value in
            option == "--module" ? URL(filePath: value, directoryHint: .isDirectory, relativeTo: .currentDirectory()).standardizedFileURL : nil
        }
    }
}
