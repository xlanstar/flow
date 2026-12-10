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
        .package(url: "https://github.com/xlanstar/flow-module-sdk", from: "0.3.0"),
    ],
    targets: [
        .target(
            name: "MyModule",
            dependencies: [.product(name: "FlowModuleSDK", package: "flow-module-sdk")],
            // FlowMetalLibrary compiles Shaders/*.metal into MyModule.metallib; SwiftPM must not compile them too.
            exclude: ["Shaders"],
            plugins: [.plugin(name: "FlowMetalLibrary", package: "flow-module-sdk")]
        ),
        .testTarget(
            name: "MyModuleTests",
            dependencies: ["MyModule", .product(name: "FlowModuleSDKTesting", package: "flow-module-sdk")]
        ),
    ]
)
