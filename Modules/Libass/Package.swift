// swift-tools-version: 6.2
import PackageDescription

// Release drops reflection metadata, which C struct fields drag in (docs/architecture/packages.md#optimization-levels).
let noReflection: [SwiftSetting] = [.unsafeFlags(["-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))]

let package = Package(
    name: "Libass",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowLibass", targets: ["FlowLibass"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
    ],
    targets: [
        // Modules depend only on the contract (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowLibass",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                "libass", "fribidi",
            ],
            swiftSettings: noReflection
        ),
        // Built by scripts/build-libass.sh (THIRD_PARTY_NOTICES.md): libass with FreeType and HarfBuzz as one static
        // library; FriBidi (LGPL) as a dynamic framework, which libass calls.
        .binaryTarget(name: "libass", path: "../../Vendor/libass.xcframework"),
        .binaryTarget(name: "fribidi", path: "../../Vendor/fribidi.xcframework"),
        .testTarget(
            name: "FlowLibassTests",
            dependencies: ["FlowLibass", "libass", .product(name: "FlowTestSupport", package: "Core")],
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
