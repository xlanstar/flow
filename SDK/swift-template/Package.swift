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
            dependencies: [
                // Names the SDK after this module's id: Flow also loads other Swift modules, each with its own copy of it.
                .product(name: "FlowModuleSDK", package: "flow-module-sdk", moduleAliases: ["FlowModuleSDK": "FlowModuleSDK_com_example_mymodule"]),
            ],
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
