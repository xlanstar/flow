// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VapourSynth",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowVapourSynth", targets: ["FlowVapourSynth"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../../Packages/ModuleUI"),
    ],
    targets: [
        // Modules depend only on the contract and FlowModuleUI (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowVapourSynth",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                "CVapourSynth",
            ],
            // Keeps reflection metadata, unlike the other C-bridging modules (docs/architecture/packages.md#optimization-levels):
            // SwiftUI finds the settings page's `@State` and `@Environment` through it.
            resources: [.process("Localizable.xcstrings")]
        ),
        // VapourSynth R82's headers, unmodified, with their license (THIRD_PARTY_NOTICES.md). Nothing links VapourSynth:
        // FlowVapourSynth loads it with dlopen.
        .target(name: "CVapourSynth", exclude: ["include/COPYING.LESSER"]),
        .testTarget(
            name: "FlowVapourSynthTests",
            dependencies: ["FlowVapourSynth", "CVapourSynth", .product(name: "FlowTestSupport", package: "Core")]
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
