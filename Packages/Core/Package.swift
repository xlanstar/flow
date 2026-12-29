// swift-tools-version: 6.2
import PackageDescription

// For targets off the data plane: Release optimizes for size (docs/architecture/packages.md#optimization-levels).
let optimizeForSize: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]

let package = Package(
    name: "Core",
    // `PlayerError` and settings messages (docs/architecture/player-api.md#localization).
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        // Contract: what modules, UI, and automation compile against.
        .library(name: "FlowMedia", targets: ["FlowMedia"]),
        .library(name: "FlowDiagnostics", targets: ["FlowDiagnostics"]),
        .library(name: "FlowPlayerAPI", targets: ["FlowPlayerAPI"]),
        .library(name: "FlowSettingsAPI", targets: ["FlowSettingsAPI"]),
        .library(name: "FlowModuleAPI", targets: ["FlowModuleAPI"]),
        // Kernel: only Composition, IntegrationTests, and Benchmarks link them (docs/architecture/packages.md#layers).
        .library(name: "FlowComponents", targets: ["FlowComponents"]),
        .library(name: "FlowGraph", targets: ["FlowGraph"]),
        .library(name: "FlowController", targets: ["FlowController"]),
        .library(name: "FlowSettings", targets: ["FlowSettings"]),
        .library(name: "FlowEngine", targets: ["FlowEngine"]),
        .library(name: "FlowModuleHost", targets: ["FlowModuleHost"]),
        // Development: tests and benchmarks only; here because Core's own tests use them.
        .library(name: "FlowSampling", targets: ["FlowSampling"]),
        .library(name: "FlowTestSupport", targets: ["FlowTestSupport"]),
    ],
    traits: [
        .trait(
            name: "Metrics",
            description: "Compile in FlowMetrics counters. Off for the release app; on for Benchmarks and tests."
        ),
    ],
    targets: [
        // Dependencies only point down (docs/architecture/packages.md#dependency-direction); each layer lives under Sources/<layer>/.
        // Contract: {FlowModuleAPI, FlowSettingsAPI} → FlowPlayerAPI → {FlowMedia, FlowDiagnostics}.
        .target(name: "FlowMedia", path: "Sources/Contract/FlowMedia"),
        .target(name: "FlowDiagnostics", path: "Sources/Contract/FlowDiagnostics"),
        // Commands, properties, and events only: what UI and automation may touch (docs/architecture/player-api.md).
        .target(
            name: "FlowPlayerAPI",
            dependencies: ["FlowMedia", "FlowDiagnostics"],
            path: "Sources/Contract/FlowPlayerAPI",
            resources: [.process("Localizable.xcstrings")]
        ),
        // The user's settings files, for frontends only: modules never see them (docs/architecture/player-api.md#settings).
        .target(
            name: "FlowSettingsAPI",
            dependencies: ["FlowPlayerAPI"],
            path: "Sources/Contract/FlowSettingsAPI",
            resources: [.process("Localizable.xcstrings")],
            swiftSettings: optimizeForSize
        ),
        .target(
            name: "FlowModuleAPI",
            dependencies: ["FlowMedia", "FlowDiagnostics", "FlowPlayerAPI"],
            path: "Sources/Contract/FlowModuleAPI"
        ),

        // Kernel: FlowEngine → {FlowGraph, FlowComponents, FlowController}; FlowSettings → FlowController;
        // FlowModuleHost → FlowComponents.
        .target(name: "FlowComponents", dependencies: ["FlowModuleAPI"], path: "Sources/Kernel/FlowComponents"),
        .target(name: "FlowGraph", dependencies: ["FlowModuleAPI", "FlowPlayerAPI"], path: "Sources/Kernel/FlowGraph"),
        // `PlayerController`, the `PlayerAPI` implementation the engine drives.
        .target(
            name: "FlowController",
            dependencies: ["FlowPlayerAPI", "FlowDiagnostics"],
            path: "Sources/Kernel/FlowController",
            swiftSettings: optimizeForSize
        ),
        // settings.json and input.conf: reads, watches, and writes them, applied through `SettingsSink`.
        .target(
            name: "FlowSettings",
            dependencies: ["FlowController", "FlowSettingsAPI", "FlowDiagnostics"],
            path: "Sources/Kernel/FlowSettings",
            swiftSettings: optimizeForSize
        ),
        .target(
            name: "FlowEngine",
            dependencies: ["FlowGraph", "FlowComponents", "FlowController", "FlowDiagnostics"],
            path: "Sources/Kernel/FlowEngine"
        ),
        .target(
            name: "FlowModuleHost",
            dependencies: ["FlowComponents", "FlowDiagnostics"],
            path: "Sources/Kernel/FlowModuleHost",
            swiftSettings: optimizeForSize
        ),

        // Development.
        .target(name: "FlowSampling", path: "Sources/Development/FlowSampling"),
        .target(
            name: "FlowTestSupport",
            dependencies: ["FlowDiagnostics", "FlowModuleAPI", "FlowPlayerAPI"],
            path: "Sources/Development/FlowTestSupport"
        ),

        .testTarget(name: "FlowMediaTests", dependencies: ["FlowMedia"], path: "Tests/Contract/FlowMediaTests"),
        .testTarget(
            name: "FlowDiagnosticsTests",
            dependencies: ["FlowDiagnostics"],
            path: "Tests/Contract/FlowDiagnosticsTests"
        ),
        .testTarget(
            name: "FlowPlayerAPITests",
            dependencies: ["FlowPlayerAPI"],
            path: "Tests/Contract/FlowPlayerAPITests"
        ),
        .testTarget(
            name: "FlowSettingsAPITests",
            dependencies: ["FlowSettingsAPI"],
            path: "Tests/Contract/FlowSettingsAPITests"
        ),
        .testTarget(
            name: "FlowModuleAPITests",
            dependencies: ["FlowModuleAPI"],
            path: "Tests/Contract/FlowModuleAPITests"
        ),
        .testTarget(
            name: "FlowGraphTests",
            dependencies: ["FlowGraph", "FlowTestSupport"],
            path: "Tests/Kernel/FlowGraphTests",
            resources: [.copy("Golden")]
        ),
        .testTarget(
            name: "FlowControllerTests",
            dependencies: ["FlowController"],
            path: "Tests/Kernel/FlowControllerTests"
        ),
        .testTarget(
            name: "FlowSettingsTests",
            dependencies: ["FlowSettings", "FlowSettingsAPI"],
            path: "Tests/Kernel/FlowSettingsTests"
        ),
        .testTarget(
            name: "FlowEngineTests",
            dependencies: ["FlowEngine", "FlowComponents", "FlowSampling", "FlowTestSupport"],
            path: "Tests/Kernel/FlowEngineTests"
        ),
        .testTarget(
            name: "FlowModuleHostTests",
            dependencies: ["FlowModuleHost", "FlowComponents", "FlowController"],
            path: "Tests/Kernel/FlowModuleHostTests"
        ),
        .testTarget(
            name: "FlowSamplingTests",
            dependencies: ["FlowSampling"],
            path: "Tests/Development/FlowSamplingTests"
        ),
        .testTarget(
            name: "FlowTestSupportTests",
            dependencies: ["FlowTestSupport"],
            path: "Tests/Development/FlowTestSupportTests"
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
