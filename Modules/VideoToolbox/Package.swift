// swift-tools-version: 6.2
import PackageDescription

// Release drops reflection metadata, which C struct fields drag in (docs/architecture/packages.md#optimization-levels).
let noReflection: [SwiftSetting] = [.unsafeFlags(["-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))]

let package = Package(
    name: "VideoToolbox",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowVideoToolbox", targets: ["FlowVideoToolbox"]),
    ],
    traits: [
        .trait(name: "Metrics", description: "Compile in the benchmark probes (tests, Benchmarks); off for the app."),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../../Vendor"),
    ],
    targets: [
        .target(
            name: "FlowVideoToolbox",
            dependencies: [
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                // FFmpeg's H.264 / HEVC parser gives each packet its display order (FrameReorder).
                .product(name: "libavcodec", package: "Vendor"),
                .product(name: "libavutil", package: "Vendor"),
                // libavcodec links it.
                .product(name: "libswresample", package: "Vendor"),
            ],
            swiftSettings: noReflection
        ),
        .testTarget(
            name: "FlowVideoToolboxTests",
            dependencies: ["FlowVideoToolbox", .product(name: "FlowTestSupport", package: "Core")],
            // SwiftPM copies the FFmpeg frameworks next to the products; test bundles (Contents/MacOS) need three levels up.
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
