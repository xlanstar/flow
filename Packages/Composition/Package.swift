// swift-tools-version: 6.2
import PackageDescription

// Composition root (docs/architecture/modules.md#module-model): the only place that assembles `Modules/*`.
// FlowMac and Benchmarks/Playback both build their player from it, so what is measured is what ships.
let package = Package(
    name: "Composition",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowComposition", targets: ["FlowComposition"]),
    ],
    traits: [
        .trait(name: "Metrics", description: "Enable FlowMetrics counters in Core and Metal (Benchmarks); off for the app."),
    ],
    dependencies: [
        .package(
            path: "../Core",
            traits: [.trait(name: "Metrics", condition: .when(traits: ["Metrics"]))]
        ),
        .package(path: "../ModuleUI"),
        .package(path: "../../Modules/File"),
        .package(path: "../../Modules/Network"),
        .package(path: "../../Modules/FFmpeg"),
        .package(path: "../../Modules/VideoToolbox"),
        .package(path: "../../Modules/Dav1d"),
        .package(path: "../../Modules/AVAudio"),
        .package(path: "../../Modules/CoreAudio"),
        .package(path: "../../Modules/Libass"),
        .package(path: "../../Modules/Effects"),
        .package(path: "../../Modules/VapourSynth"),
        .package(path: "../../Modules/SVP"),
        .package(path: "../../Modules/UserShaders"),
        .package(path: "../../Modules/External"),
        .package(
            path: "../../Modules/Metal",
            traits: [.trait(name: "Metrics", condition: .when(traits: ["Metrics"]))]
        ),
    ],
    targets: [
        .target(
            name: "FlowComposition",
            // -O targets before -Osize ones: the link keeps the first copy of a shared specialization
            // (docs/architecture/packages.md#optimization-levels). FlowEngine is last among -O: it brings in FlowController.
            dependencies: [
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowComponents", package: "Core"),
                .product(name: "FlowFile", package: "File"),
                .product(name: "FlowNetwork", package: "Network"),
                .product(name: "FlowFFmpeg", package: "FFmpeg"),
                .product(name: "FlowVideoToolbox", package: "VideoToolbox"),
                .product(name: "FlowDav1d", package: "Dav1d"),
                .product(name: "FlowAVAudio", package: "AVAudio"),
                .product(name: "FlowCoreAudio", package: "CoreAudio"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowLibass", package: "Libass"),
                .product(name: "FlowEffects", package: "Effects"),
                .product(name: "FlowVapourSynth", package: "VapourSynth"),
                .product(name: "FlowSVP", package: "SVP"),
                .product(name: "FlowUserShaders", package: "UserShaders"),
                .product(name: "FlowExternal", package: "External"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowEngine", package: "Core"),
                .product(name: "FlowController", package: "Core"),
                .product(name: "FlowSettingsAPI", package: "Core"),
                .product(name: "FlowSettings", package: "Core"),
                .product(name: "FlowModuleHost", package: "Core"),
            ]
        ),
        // Structural invariants of the shipped player (docs/benchmark.md#structural-metrics); needs `--traits Metrics`.
        // Its own package, so no other test moves the process-wide counters.
        .testTarget(
            name: "FlowCompositionTests",
            dependencies: [
                "FlowComposition",
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowEngine", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowModuleHost", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowComponents", package: "Core"),
                .product(name: "FlowSettingsAPI", package: "Core"),
                .product(name: "FlowTestSupport", package: "Core"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowUserShaders", package: "UserShaders"),
                .product(name: "FlowVapourSynth", package: "VapourSynth"),
            ],
            // mpv's screenshots of user shaders, and the clip and shaders they took (scripts/make-shader-goldens.py).
            resources: [.copy("ShaderGoldens")]
        ),
    ],
    swiftLanguageModes: [.v6]
)

// Same in every Flow package and the app target (project.yml); keep in sync.
for target in package.targets where [.regular, .executable, .test].contains(target.type) {
    target.swiftSettings = (target.swiftSettings ?? []) + [
        .enableUpcomingFeature("MemberImportVisibility"),
        .enableUpcomingFeature("ExistentialAny"),
        .enableUpcomingFeature("InternalImportsByDefault"),
        .treatAllWarnings(as: .error),
    ]
}
