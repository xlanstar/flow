// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AVAudio",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowAVAudio", targets: ["FlowAVAudio"]),
    ],
    traits: [
        .trait(name: "Metrics", description: "Compile in the benchmark probes (tests, Benchmarks); off for the app."),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
    ],
    targets: [
        .target(
            name: "FlowAVAudio",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
            ]
        ),
        .testTarget(name: "FlowAVAudioTests", dependencies: ["FlowAVAudio"]),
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
