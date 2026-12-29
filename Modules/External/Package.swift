// swift-tools-version: 6.2
import PackageDescription

// Release drops reflection metadata, which C struct fields drag in (docs/architecture/packages.md#optimization-levels).
let noReflection: [SwiftSetting] = [.unsafeFlags(["-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))]

let package = Package(
    name: "External",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowExternal", targets: ["FlowExternal"]),
        // Runs SDK/conformance/scenarios against a module; `flow-module test` calls it (docs/architecture/modules.md#sdk).
        .executable(name: "flow-module-conformance", targets: ["FlowModuleConformance"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../Metal"),
        .package(path: "../../Packages/ModuleSDK"),
        .package(path: "../../Packages/ModuleTools"),
    ],
    targets: [
        .target(
            name: "FlowExternal",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                // The runtime of the nodes modules register (docs/architecture/packages.md#dependency-direction).
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowModuleABI", package: "ModuleSDK"),
                .product(name: "FlowModuleFormat", package: "ModuleTools"),
            ],
            swiftSettings: noReflection
        ),
        .executableTarget(
            name: "FlowModuleConformance",
            dependencies: [
                "AllocationCounter",
                "FlowExternal",
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowModuleABI", package: "ModuleSDK"),
                .product(name: "FlowModuleFormat", package: "ModuleTools"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowTestSupport", package: "Core"),
            ],
            // SDK/conformance/scenarios as SDKFiles.conformanceScenarios, so the runner needs no checkout.
            plugins: [.plugin(name: "EmbedSDKFiles", package: "ModuleTools")]
        ),
        // Counts a thread's heap allocations: for the runner's encode checks, and compiled into TestModules.
        .target(name: "AllocationCounter"),
        .testTarget(
            name: "FlowExternalTests",
            dependencies: [
                "FlowExternal",
                "FlowModuleConformance",
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowTestSupport", package: "Core"),
            ]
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
