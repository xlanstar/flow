// swift-tools-version: 6.2
import PackageDescription

// Release drops reflection metadata, which C struct fields drag in (docs/architecture/packages.md#optimization-levels).
let noReflection: [SwiftSetting] = [.unsafeFlags(["-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))]

let package = Package(
    name: "Dav1d",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowDav1d", targets: ["FlowDav1d"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
    ],
    targets: [
        // Modules depend only on the contract (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowDav1d",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                "dav1d",
            ],
            swiftSettings: noReflection
        ),
        // Built by scripts/build-dav1d.sh (THIRD_PARTY_NOTICES.md): a static library.
        .binaryTarget(name: "dav1d", path: "../../Vendor/dav1d.xcframework"),
        .testTarget(
            name: "FlowDav1dTests",
            dependencies: ["FlowDav1d", .product(name: "FlowTestSupport", package: "Core")]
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
