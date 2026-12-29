// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "UserShaders",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowUserShaders", targets: ["FlowUserShaders"]),
    ],
    dependencies: [
        .package(path: "../../Packages/Core"),
        .package(path: "../../Packages/ModuleUI"),
        .package(path: "../Metal"),
        .package(path: "../GLSL"),
    ],
    targets: [
        // Modules depend only on the contract, FlowModuleUI, runtime modules, and language frontends
        // (docs/architecture/packages.md#dependency-direction).
        .target(
            name: "FlowUserShaders",
            dependencies: [
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowGLSL", package: "GLSL"),
            ]
        ),
        .testTarget(
            name: "FlowUserShadersTests",
            dependencies: [
                "FlowUserShaders",
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowModuleUI", package: "ModuleUI"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowGLSL", package: "GLSL"),
                .product(name: "FlowTestSupport", package: "Core"),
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
