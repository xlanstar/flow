// swift-tools-version: 6.2
import PackageDescription

// App-layer playback history (docs/architecture/packages.md#layers): resume points and per-file overrides in SwiftData,
// applied to the player only through Commands and Properties (FlowPlayerAPI).
let package = Package(
    name: "Library",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowLibrary", targets: ["FlowLibrary"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .target(
            name: "FlowLibrary",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowSettingsAPI", package: "Core"),
            ],
            // Off the data plane: Release optimizes for size (docs/architecture/packages.md#optimization-levels).
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        ),
        .testTarget(
            name: "FlowLibraryTests",
            dependencies: [
                "FlowLibrary",
                // Tests drive a real `PlayerController` with stub command handlers instead of an engine.
                .product(name: "FlowController", package: "Core"),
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
