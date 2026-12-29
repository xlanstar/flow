// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Effects",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowEffects", targets: ["FlowEffects"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../Metal"),
    ],
    targets: [
        // Modules depend only on the contract and runtime modules (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowEffects",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowMetal", package: "Metal"),
            ],
            // Shaders/*.metal into FlowEffects.metallib at build time.
            plugins: [.plugin(name: "MetalLibraryPlugin", package: "Metal")]
        ),
        .testTarget(
            name: "FlowEffectsTests",
            dependencies: ["FlowEffects", .product(name: "FlowTestSupport", package: "Core")]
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
