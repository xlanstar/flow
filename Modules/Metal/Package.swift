// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Metal",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowMetal", targets: ["FlowMetal"]),
        // For modules with shaders of their own.
        .plugin(name: "MetalLibraryPlugin", targets: ["MetalLibraryPlugin"]),
    ],
    traits: [
        .trait(name: "Metrics", description: "Enable Core's FlowMetrics counters and compile in the benchmark probes (tests, Benchmarks)."),
    ],
    dependencies: [
        .package(
            path: "../../Packages/Core",
            traits: [.trait(name: "Metrics", condition: .when(traits: ["Metrics"]))]
        ),
    ],
    targets: [
        // Modules depend only on the contract (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowMetal",
            dependencies: [
                "FlowShaderABI",
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
            ],
            plugins: ["MetalLibraryPlugin"]
        ),
        // Shaders/Include/Flow/ShaderABI.h for Swift: binding indices, function constants, and uniforms.
        .target(name: "FlowShaderABI"),
        // Compiles a package's Shaders/*.metal into <target>.metallib at build time (docs/architecture.md#technology); no
        // runtime source compile.
        .plugin(name: "MetalLibraryPlugin", capability: .buildTool()),
        .testTarget(
            name: "FlowMetalTests",
            dependencies: ["FlowMetal", "FlowShaderABI", .product(name: "FlowTestSupport", package: "Core")]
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
