import AppKit
import BenchmarkSupport
@_spi(Benchmark) import FlowComposition
import FlowPlayerAPI
import FlowSampling
import Foundation

/// Flow's engine (the app's composition root) playing a file in the probe's window, without FlowMac: separates the
/// engine from the app's window when WindowServer keeps compositing.
@MainActor
enum EngineRun {
    static func run(file: URL, options: Options) async throws {
        let backdrop = Windows.backdrop()
        defer { backdrop.close() }
        let style = options.window
        let window = Windows.make(size: options["window"].flatMap(Options.size) ?? CGSize(width: 1280, height: 720), style: style)
        // Without the user's settings files, like the playback scenarios.
        let player = try FlowPlayer(modules: FlowModules.all)
        guard let view = player.makeVideoView() else { throw ProbeError("no video view") }
        // `--late-window`: attach and load before the view is in a window, as FlowMac does.
        let late = options.has("late-window")
        if !late { show(view, in: window, style: style) }
        try await player.attach(view)
        try player.api.set(.audioMute, to: true)
        try await player.api.execute(.load, LoadRequest(file))
        if late {
            try? await Task.sleep(for: .seconds(1))
            show(view, in: window, style: style)
        }

        try? await Task.sleep(for: .seconds(options.number("warmup", 5)))
        let duration = options.number("duration", 8)
        let startGPU = GPUSampler.clients()
        let startUsage = try? ProcessSampler.sample()
        try? await Task.sleep(for: .seconds(duration))
        let gpu = GPUDelta(start: startGPU, end: GPUSampler.clients(), seconds: duration)
        var cpu = 0.0
        if let startUsage, let endUsage = try? ProcessSampler.sample() {
            cpu = Double(endUsage.delta(since: startUsage).cpuTimeNanoseconds) / (duration * 1e7)
        }
        print(String(
            format: "engine | WindowServer GPU %.2f%% | engine GPU %.2f%% | all GPU %.2f%% | engine CPU %.2f%% | %@",
            gpu.windowServer,
            gpu.percent([getpid()]),
            gpu.all,
            cpu,
            gpu.others(excluding: [getpid()])
        ))
        await player.shutdown()
        window.close()
    }

    private static func show(_ view: NSView, in window: NSWindow, style: WindowStyle) {
        Windows.install(view, in: window, style: style)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
