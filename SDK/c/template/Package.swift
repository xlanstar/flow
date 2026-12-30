// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MyModule",
    platforms: [.macOS(.v26)],
    products: [
        // `flow-module build` packs it with flowmodule.json into a .flowmodule.
        .library(name: "MyModule", type: .dynamic, targets: ["MyModule"]),
    ],
    dependencies: [
        .package(url: "https://github.com/xlanstar/flow-module-sdk", from: "0.4.0"),
    ],
    targets: [
        // A module exports only its entry point, so it has no public headers.
        .target(
            name: "MyModule",
            dependencies: [.product(name: "FlowModuleABI", package: "flow-module-sdk")],
            // FlowMetalLibrary compiles Shaders/*.metal into MyModule.metallib; SwiftPM must not compile them too.
            exclude: ["Shaders"],
            publicHeadersPath: ".",
            plugins: [.plugin(name: "FlowMetalLibrary", package: "flow-module-sdk")]
        ),
        // Swift tests of the C module, with FlowModuleSDKTesting's fake Flow.
        .testTarget(
            name: "MyModuleTests",
            dependencies: ["MyModule", .product(name: "FlowModuleSDKTesting", package: "flow-module-sdk")]
        ),
    ]
)
