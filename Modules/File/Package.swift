// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "File",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowFile", targets: ["FlowFile"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
    ],
    targets: [
        .target(
            name: "FlowFile",
            dependencies: [.product(name: "FlowModuleAPI", package: "Core")]
        ),
        .testTarget(
            name: "FlowFileTests",
            dependencies: ["FlowFile", .product(name: "FlowTestSupport", package: "Core")]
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
