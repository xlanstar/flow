// swift-tools-version: 6.2
import PackageDescription

// package-benchmark only discovers targets whose parent directory is named `Benchmarks`.
let benchmark: [Target.Dependency] = [.product(name: "Benchmark", package: "benchmark")]
let plugins: [Target.PluginUsage] = [.plugin(name: "BenchmarkPlugin", package: "benchmark")]

let package = Package(
    name: "Benchmarks",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/ordo-one/benchmark", from: "1.38.1"),
        .package(path: "../Packages/Core", traits: ["Metrics"]),
        // Playback builds its player from the app's composition root (docs/benchmark.md#principles), with counters on.
        .package(path: "../Packages/Composition", traits: ["Metrics"]),
        .package(path: "../Modules/Metal", traits: ["Metrics"]),
        .package(path: "../Modules/VideoToolbox", traits: ["Metrics"]),
        .package(path: "../Modules/AVAudio", traits: ["Metrics"]),
        .package(path: "../Modules/FFmpeg"),
        .package(path: "../Modules/Libass"),
        .package(path: "../Modules/Effects"),
        .package(path: "../Modules/External"),
    ],
    targets: [
        // Environment checks for every target; corpus lookup for Playback and Compete.
        .target(
            name: "BenchmarkSupport",
            path: "Support",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreAudio")]
        ),
        // Per-thread allocation counts for Playback, which cannot use malloc-interposer (docs/benchmark.md#infrastructure).
        .target(name: "MallocCounter", path: "MallocCounter"),
        // Hot path micro benchmarks; gated against Thresholds/ and the baseline.
        .executableTarget(
            name: "Micro",
            dependencies: benchmark + [
                "BenchmarkSupport",
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowEngine", package: "Core"),
                .product(name: "FlowGraph", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowTestSupport", package: "Core"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowVideoToolbox", package: "VideoToolbox"),
                .product(name: "FlowAVAudio", package: "AVAudio"),
                .product(name: "FlowFFmpeg", package: "FFmpeg"),
                .product(name: "FlowLibass", package: "Libass"),
                .product(name: "FlowExternal", package: "External"),
            ],
            path: "Micro",
            plugins: plugins
        ),
        // Playback scenarios (`Scenario.all`), presented offscreen; each iteration runs in a `PlaybackWorker` process.
        .executableTarget(
            name: "Playback",
            dependencies: benchmark + ["BenchmarkSupport", "PlaybackWorkload"],
            path: "Playback",
            plugins: plugins
        ),
        // One Playback iteration per process; built beside `Playback` (`scripts/bench.sh`).
        .executableTarget(name: "PlaybackWorker", dependencies: ["PlaybackWorkload"], path: "PlaybackWorker"),
        // The player workload and its metrics, shared by `Playback` and `PlaybackWorker`.
        .target(
            name: "PlaybackWorkload",
            dependencies: benchmark + [
                "BenchmarkSupport",
                "MallocCounter",
                .product(name: "FlowDiagnostics", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowEngine", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowModuleHost", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowSampling", package: "Core"),
                // `MockFrameRuntime` for the Frame Graph scenario.
                .product(name: "FlowTestSupport", package: "Core"),
                .product(name: "FlowComposition", package: "Composition"),
                .product(name: "FlowMetal", package: "Metal"),
            ],
            path: "PlaybackWorkload",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        // The playback metrics computed from recorded samples; run by scripts/test.sh.
        .testTarget(name: "PlaybackWorkloadTests", dependencies: ["PlaybackWorkload"], path: "Tests/PlaybackWorkloadTests"),
        .executableTarget(name: "Size", dependencies: benchmark, path: "Size", plugins: plugins),
        // Flow.app against other players on screen (docs/benchmark.md#comparison-with-other-players); report only.
        .executableTarget(
            name: "Compete",
            dependencies: benchmark + ["BenchmarkSupport", .product(name: "FlowSampling", package: "Core")],
            path: "Compete",
            linkerSettings: [.linkedFramework("IOKit")],
            plugins: plugins
        ),
        // Synthetic frames through AVSampleBufferDisplayLayer on screen: direct compositing per format; report only.
        .executableTarget(
            name: "Compositing",
            dependencies: [
                "BenchmarkSupport",
                .product(name: "FlowSampling", package: "Core"),
                .product(name: "FlowComposition", package: "Composition"),
                .product(name: "FlowPlayerAPI", package: "Core"),
            ],
            path: "Compositing",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        // One frame of every codec, pixel format, and color space through the shipped player offscreen, as a contact
        // sheet against the reference (docs/architecture.md#testing); report only.
        .executableTarget(
            name: "FormatMatrix",
            dependencies: [
                .product(name: "FlowComposition", package: "Composition"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowMetal", package: "Metal"),
            ],
            path: "FormatMatrix"
        ),
        // GPU time of the display pass and FlowEffects' shaders per case, and how far a change moves their output;
        // report only.
        .executableTarget(
            name: "ShaderBench",
            dependencies: [
                .product(name: "FlowGraph", package: "Core"),
                .product(name: "FlowMedia", package: "Core"),
                .product(name: "FlowModuleAPI", package: "Core"),
                .product(name: "FlowPlayerAPI", package: "Core"),
                .product(name: "FlowMetal", package: "Metal"),
                .product(name: "FlowEffects", package: "Effects"),
            ],
            path: "ShaderBench",
            exclude: ["ab.py"]
        ),
        // Flow.app launched on screen until its first frame (PERF-02); gated by budgets only.
        .executableTarget(
            name: "Launch",
            dependencies: benchmark + ["BenchmarkSupport"],
            path: "Launch",
            plugins: plugins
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
