// swift-tools-version: 6.2
import PackageDescription

// Release drops reflection metadata, which C struct fields drag in (docs/architecture/packages.md#optimization-levels).
let noReflection: [SwiftSetting] = [.unsafeFlags(["-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))]

let package = Package(
    name: "FFmpeg",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowFFmpeg", targets: ["FlowFFmpeg"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../../Vendor"),
    ],
    targets: [
        .target(
            name: "FlowFFmpeg",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "libavformat", package: "Vendor"),
                .product(name: "libavcodec", package: "Vendor"),
                .product(name: "libavutil", package: "Vendor"),
                .product(name: "libswresample", package: "Vendor"),
            ],
            swiftSettings: noReflection
        ),
        .testTarget(
            name: "FlowFFmpegTests",
            dependencies: [
                "FlowFFmpeg", .product(name: "libavformat", package: "Vendor"), .product(name: "libavutil", package: "Vendor"),
                .product(name: "FlowTestSupport", package: "Core"),
            ],
            // SwiftPM copies the frameworks next to the products; executables find them via `@loader_path`,
            // test bundles (Contents/MacOS) need three levels up.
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
