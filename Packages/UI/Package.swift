// swift-tools-version: 6.2
import PackageDescription

// App-layer SwiftUI (docs/architecture/packages.md#dependency-direction): talks to the player only through Commands and Properties (FlowPlayerAPI).
// Never depends on FlowEngine or Modules/*; video arrives through a generic view slot.
let package = Package(
    name: "UI",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowUI", targets: ["FlowUI"]),
    ],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../ModuleUI"),
    ],
    targets: [
        .target(
            name: "FlowUI",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowSettingsAPI", package: "Core"),
            ],
            resources: [.process("Localizable.xcstrings")],
            // Off the data plane: Release optimizes for size (docs/architecture/packages.md#optimization-levels).
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        ),
        .testTarget(
            name: "FlowUITests",
            dependencies: [
                "FlowUI",
                // Tests drive a real `PlayerController` with stub command handlers instead of an engine, and a real
                // `SettingsFile` on a temporary directory.
                .product(name: "FlowController", package: "Core"),
                .product(name: "FlowSettings", package: "Core"),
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
