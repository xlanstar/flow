// swift-tools-version: 6.2
import PackageDescription

// What third-party module authors build against (docs/architecture/packages.md#分層): depends on nothing else in Flow
// and uses no unsafeFlags, which SwiftPM rejects in a dependency referenced by version.
let package = Package(
    name: "ModuleSDK",
    platforms: [.macOS(.v26)],
    products: [
        // include/flow_module.h: the C ABI of modules loaded at run time.
        .library(name: "FlowModuleABI", targets: ["FlowModuleABI"]),
        // Swift protocols over the ABI; authors link it statically into their module.
        .library(name: "FlowModuleSDK", targets: ["FlowModuleSDK"]),
        // A fake Flow that drives a module through the ABI, for authors' tests.
        .library(name: "FlowModuleSDKTesting", targets: ["FlowModuleSDKTesting"]),
        // Compiles the package's Shaders/*.metal into <target>.metallib.
        .plugin(name: "FlowModuleShaders", targets: ["FlowModuleShaders"]),
    ],
    targets: [
        .target(name: "FlowModuleABI"),
        .target(name: "FlowModuleSDK", dependencies: ["FlowModuleABI"]),
        .target(name: "FlowModuleSDKTesting", dependencies: ["FlowModuleABI", "FlowModuleSDK", "FlowModuleSDKAllocationCounter"]),
        // Counts a thread's heap allocations for FlowModuleSDKTesting; not a product.
        .target(name: "FlowModuleSDKAllocationCounter"),
        .plugin(name: "FlowModuleShaders", capability: .buildTool()),
        .testTarget(name: "FlowModuleABITests", dependencies: ["FlowModuleABI"]),
        // Sample.metal: compiled by the tests; FlowModuleShaders compiles only a package's Shaders/ (FlowModuleCLITests).
        .testTarget(name: "FlowModuleSDKTests", dependencies: ["FlowModuleSDK", "FlowModuleSDKTesting"], exclude: ["Sample.metal"]),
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
