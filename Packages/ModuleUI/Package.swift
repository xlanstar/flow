// swift-tools-version: 6.2
import PackageDescription

// The modules' UI contract (docs/architecture/modules.md#module-ui): SwiftUI views modules register and frontends show.
// Outside Core, which never imports SwiftUI (docs/architecture/packages.md#imports).
let package = Package(
    name: "ModuleUI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowModuleUI", targets: ["FlowModuleUI"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .target(
            name: "FlowModuleUI",
            dependencies: [
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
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
