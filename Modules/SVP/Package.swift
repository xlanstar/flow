// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SVP",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowSVP", targets: ["FlowSVP"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../../Packages/ModuleUI"),
        .package(path: "../VapourSynth"),
    ],
    targets: [
        // Modules depend only on the contract, FlowModuleUI, and runtime modules (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowSVP",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowVapourSynth", package: "VapourSynth"),
            ],
            resources: [.process("Localizable.xcstrings")]
        ),
        .testTarget(
            name: "FlowSVPTests",
            dependencies: [
                "FlowSVP",
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowVapourSynth", package: "VapourSynth"),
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
