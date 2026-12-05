// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Network",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowNetwork", targets: ["FlowNetwork"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
    ],
    targets: [
        .target(
            name: "FlowNetwork",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                "libsmb2",
            ]
        ),
        // Built by scripts/build-libsmb2.sh (THIRD_PARTY_NOTICES.md): LGPL, so a dynamic framework.
        .binaryTarget(name: "libsmb2", path: "../../Vendor/libsmb2.xcframework"),
        .testTarget(
            name: "FlowNetworkTests",
            dependencies: ["FlowNetwork", "libsmb2", .product(name: "FlowTestSupport", package: "Core")],
            // SwiftPM copies the framework next to the products; test bundles (Contents/MacOS) need three levels up.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])]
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
