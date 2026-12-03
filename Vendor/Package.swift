// swift-tools-version: 6.2
import PackageDescription

// FFmpeg's frameworks (LGPL, dynamic; THIRD_PARTY_NOTICES.md), built by scripts/build-ffmpeg.sh. Declared once here:
// FlowFFmpeg and FlowVideoToolbox both link them, and SwiftPM rejects a binary target declared by two packages.
let package = Package(
    name: "Vendor",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "libavformat", targets: ["libavformat"]),
        .library(name: "libavcodec", targets: ["libavcodec"]),
        .library(name: "libavutil", targets: ["libavutil"]),
        .library(name: "libswresample", targets: ["libswresample"]),
    ],
    targets: [
        .binaryTarget(name: "libavformat", path: "libavformat.xcframework"),
        .binaryTarget(name: "libavcodec", path: "libavcodec.xcframework"),
        .binaryTarget(name: "libavutil", path: "libavutil.xcframework"),
        .binaryTarget(name: "libswresample", path: "libswresample.xcframework"),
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
