// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GLSL",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowGLSL", targets: ["FlowGLSL"]),
    ],
    targets: [
        // A language frontend (GLSL → SPIR-V → MSL with reflection) that depends on no Flow target.
        .target(name: "FlowGLSL", dependencies: ["glslang", "SPIRV-Cross"]),
        // Built by scripts/build-glslang.sh (THIRD_PARTY_NOTICES.md): static libraries behind C APIs.
        .binaryTarget(name: "glslang", path: "../../Vendor/glslang.xcframework"),
        .binaryTarget(name: "SPIRV-Cross", path: "../../Vendor/SPIRV-Cross.xcframework"),
        .testTarget(name: "FlowGLSLTests", dependencies: ["FlowGLSL"], resources: [.copy("Shaders")]),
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
