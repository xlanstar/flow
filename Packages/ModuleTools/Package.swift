// swift-tools-version: 6.2
import PackageDescription

// Reads and checks .flowmodule bundles, for Flow's loader and the authors' tools (docs/architecture/packages.md#layers):
// system frameworks only, nothing else in Flow.
let package = Package(
    name: "ModuleTools",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowModuleFormat", targets: ["FlowModuleFormat"]),
        // The authors' command line tool (docs/architecture/modules.md#sdk).
        .executable(name: "flow-module", targets: ["FlowModuleCLI"]),
        // Also embeds the conformance scenarios into flow-module-conformance (Modules/External).
        .plugin(name: "EmbedSDKFiles", targets: ["EmbedSDKFiles"]),
    ],
    targets: [
        .target(name: "FlowModuleFormat"),
        .executableTarget(name: "FlowModuleCLI", dependencies: ["FlowModuleFormat"], plugins: ["EmbedSDKFiles"]),
        // Embeds SDK/'s templates and the Shader ABI headers into flow-module, and the scenarios into the runner.
        .plugin(name: "EmbedSDKFiles", capability: .buildTool(), dependencies: ["EmbedFiles"]),
        .executableTarget(name: "EmbedFiles"),
        .testTarget(name: "FlowModuleFormatTests", dependencies: ["FlowModuleFormat"]),
        .testTarget(name: "FlowModuleCLITests", dependencies: ["FlowModuleCLI", "FlowModuleFormat"]),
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
