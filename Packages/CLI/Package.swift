// swift-tools-version: 6.2
import PackageDescription

// The command line tool flow (docs/cli.md). FlowCLI is what it and the app share: the flow://open link and the
// command socket, in Foundation only so the tool links no player code. FlowCLITool is the tool itself; Xcode builds the
// shipped one from the same sources (project.yml), this target is for its tests.
let package = Package(
    name: "CLI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowCLI", targets: ["FlowCLI"]),
    ],
    targets: [
        // Off the data plane: Release optimizes for size (docs/architecture/packages.md#optimization-levels).
        .target(name: "FlowCLI", swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .executableTarget(name: "FlowCLITool", dependencies: ["FlowCLI"]),
        .testTarget(name: "FlowCLITests", dependencies: ["FlowCLI", "FlowCLITool"]),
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
