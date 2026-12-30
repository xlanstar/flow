// swift-tools-version: 6.2
import PackageDescription

// End-to-end playback of generated fixtures with the real media modules and mock outputs (docs/architecture.md#testing).
// A separate package: besides Apps/ and Composition, the only place that may import FlowEngine and FlowModuleHost
// (docs/architecture/packages.md#layers).
let package = Package(
    name: "IntegrationTests",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../../Modules/File"),
        .package(path: "../../Modules/Network"),
        .package(path: "../../Modules/FFmpeg"),
        .package(path: "../../Modules/VideoToolbox"),
        .package(path: "../../Modules/Dav1d"),
        .package(path: "../../Modules/Libass"),
        .package(path: "../../Modules/VapourSynth"),
        .package(path: "../../Modules/External"),
        .package(path: "../../Modules/Metal"),
    ],
    targets: [
        .testTarget(
            name: "FlowIntegrationTests",
            dependencies: [
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowController", package: "Core"),
                .product(name: "FlowEngine", package: "Core"),
                .product(name: "FlowGraph", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowModuleHost", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowComponents", package: "Core"),
                .product(name: "FlowSampling", package: "Core"),
                .product(name: "FlowTestSupport", package: "Core"),
                .product(name: "FlowFile", package: "File"),
                .product(name: "FlowNetwork", package: "Network"),
                .product(name: "FlowFFmpeg", package: "FFmpeg"),
                .product(name: "FlowVideoToolbox", package: "VideoToolbox"),
                .product(name: "FlowDav1d", package: "Dav1d"),
                .product(name: "FlowLibass", package: "Libass"),
                .product(name: "FlowVapourSynth", package: "VapourSynth"),
                .product(name: "FlowExternal", package: "External"),
                .product(name: "FlowMetal", package: "Metal"),
            ],
            // FFmpeg and FriBidi frameworks sit next to the products; test bundles (Contents/MacOS) need three levels up.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])]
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
