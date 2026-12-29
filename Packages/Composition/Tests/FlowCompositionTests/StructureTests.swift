@_spi(Benchmark) import FlowComposition
import FlowDiagnostics
import FlowEngine
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// Structural invariants of the shipped player with real decode and Metal 4 on an offscreen display
/// (docs/benchmark.md#structural-metrics): checked on every push, so `scripts/bench.sh playback` only needs scenarios for cost.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: FlowMetrics.isEnabled, "Counters need --traits Metrics"), .requiresMetal4)
struct StructureTests {
    /// Counters and statistics at one moment; subtract two for an interval.
    struct Sample {
        var counters: CounterSnapshot
        var display: DisplayCounters
        var presenter: OffscreenStatistics.Snapshot
    }

    /// `FlowPlayer` with `FlowModules.all`, presenting offscreen like Benchmarks/Playback.
    @MainActor
    final class Offscreen {
        let player: FlowPlayer
        let surface = OffscreenSurface(size: PixelSize(width: 640, height: 360))
        private(set) var ended = false
        private var events: ObserverToken?

        /// `nodes` run after the modules' nodes; `frameNodes`: types registered and listed in `render.frame-nodes`;
        /// `scale` sets `render.scale`.
        init(_ fixture: String, nodes: [any RenderNode] = [], frameNodes: [any NodeType] = [], scale: String? = nil) async throws {
            player = try FlowPlayer(modules: FlowModules.all)
            if let scale { try player.api.set(.renderScale, to: scale) }
            for type in frameNodes {
                player.register(type)
            }
            if !frameNodes.isEmpty {
                try player.api.set(.renderFrameNodes, to: frameNodes.map { ["type": .string($0.id)] })
            }
            // After the modules, so `metal.layer` declines the offscreen surface first.
            player.register(OffscreenPresenterFactory())
            for node in nodes {
                player.register(node)
            }
            events = player.api.onEvent { [weak self] in
                if $0 == .endFile(.endOfFile) { self?.ended = true }
            }
            try await player.attach(surface.presentationSurface)
            try await player.api.execute(.load, LoadRequest(Fixtures.url(fixture)))
        }

        var sample: Sample {
            get throws {
                let presenter = try #require(surface.presenter)
                let display = try #require(player.api.statistics.display)
                return Sample(counters: FlowMetrics.snapshot(), display: display, presenter: presenter.statistics.snapshot())
            }
        }

        /// Polls on the main actor until `condition` holds; `false` after `timeout`.
        func wait(timeout: Duration = .seconds(10), _ condition: (Offscreen) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition(self) {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        var framesPresented: UInt64 { surface.presenter?.statistics.snapshot().framesPresented ?? 0 }

        /// Waits for the steady state: the decoder's surface pool stopped growing. The pool can still grow after the
        /// first frames (one more surface when a refill burst finds every surface held, later under load), and a new
        /// surface reaches the texture cache only when displayed, after its wait in the queue; so the cache must go two
        /// pool cycles of presented frames without a new surface. Never settles if surfaces are not reused.
        func warmUp() async -> Bool {
            var misses = UInt64.max
            var since: UInt64 = 0
            return await wait { offscreen in
                guard let sample = try? offscreen.sample else { return false }
                let presented = sample.presenter.framesPresented
                if sample.counters.poolMiss != misses {
                    misses = sample.counters.poolMiss
                    since = presented
                }
                let pool = UInt64(sample.display.decodedSurfaces)
                return pool > 0 && presented >= since + 2 * pool
            }
        }

        /// A sanity bound on the decoder's surfaces, not a derived maximum: VideoToolbox may also keep reference frames.
        /// The frames Flow holds without a seek (docs/architecture/engine.md#frame-budget): queued (the high water and the
        /// decoder's reorder depth, or a Frame Graph's read-ahead and the landing's frame), on the GPU, and on screen;
        /// plus the one being decoded.
        var decodedSurfaceLimit: Int {
            get throws {
                let statistics = player.api.statistics
                let source = try #require(statistics.video?.source)
                let configuration = EngineConfiguration()
                let queued: Int
                if statistics.frameSegments.isEmpty {
                    queued = try configuration.videoFrameHighWater + #require(source.reorderDepth)
                } else {
                    // docs/architecture/rendering.md#frame-graph: its byte cap only lowers it.
                    let fps = try #require(source.frameRate?.perSecond)
                    queued = max(Int((configuration.frameGraphPrereadSeconds * fps).rounded(.up)), configuration.videoFrameHighWater) + 1
                }
                return queued + Metal4DisplayRuntime.maxFramesInFlight + 1 + 1
            }
        }

        /// Samples around `duration` of the current state.
        func interval(_ duration: Duration = .milliseconds(500)) async throws -> (Sample, Sample) {
            let start = try sample
            try await Task.sleep(for: duration)
            return try (start, sample)
        }
    }

    /// Video only: CI may have no audio device.
    static let fixture = "h264-video-only.mp4"

    @Test("Playing: zero-copy, no allocation, passes match the plan, the decoder's IOSurface is sampled")
    func playing() async throws {
        let offscreen = try await Offscreen(Self.fixture)
        #expect(await offscreen.warmUp(), "Warmed up: the decoder's surfaces are reused")
        let (start, end) = try await offscreen.interval()
        #expect((end.counters - start.counters).commandBufferSubmit > 0, "Counters are live")
        try expectSteadyState(start, end, of: offscreen)
        let submitted = end.display.framesSubmitted - start.display.framesSubmitted
        #expect(submitted > 0)
        #expect(end.display.passesEncoded - start.display.passesEncoded == submitted * UInt64(offscreen.player.api.statistics.planPassCount))
        #expect(end.display.surfaceMismatches == start.display.surfaceMismatches)
        await offscreen.player.shutdown()
    }

    /// A default mov_text track drawn by libass: overlays join the one pass and the video stays zero-copy.
    @Test("Subtitles: passes match the plan, no GPU copy, overlays drawn once per change on the CPU")
    func subtitles() async throws {
        let offscreen = try await Offscreen("h264-movtext.mp4")
        #expect(offscreen.player.api.value(of: .subTrack) == 1)
        #expect(await offscreen.wait { $0.framesPresented >= 1 })
        let start = try offscreen.sample
        #expect(await offscreen.wait { $0.ended })
        let end = try offscreen.sample
        let counters = end.counters - start.counters
        #expect(counters.gpuCopy == 0)
        // Cues drawn ahead of the clock; the later ones fall in the interval.
        #expect(counters.cpuPixelAccess > 0, "\(counters)")
        let submitted = end.display.framesSubmitted - start.display.framesSubmitted
        #expect(submitted > 0)
        #expect(offscreen.player.api.statistics.planPassCount == 1)
        #expect(end.display.passesEncoded - start.display.passesEncoded == submitted)
        #expect(end.display.surfaceMismatches == start.display.surfaceMismatches)
        await offscreen.player.shutdown()
    }

    /// A node at `main` with subtitles: three passes, the overlay redrawn from the kept `OUTPUT` alone.
    @Test("Display nodes: passes match the plan and its redraws, no GPU copy")
    func nodes() async throws {
        let offscreen = try await Offscreen("h264-movtext.mp4", nodes: [InvertNode()])
        #expect(await offscreen.wait { $0.framesPresented >= 1 })
        let start = try offscreen.sample
        #expect(await offscreen.wait { $0.ended })
        let end = try offscreen.sample
        let statistics = offscreen.player.api.statistics
        #expect(statistics.planPassCount == 3)
        #expect(statistics.planRedrawPassCount == 1)
        #expect((end.counters - start.counters).gpuCopy == 0)
        let submitted = end.display.framesSubmitted - start.display.framesSubmitted
        let redrawn = end.display.framesRedrawn - start.display.framesRedrawn
        #expect(submitted > 0)
        #expect(end.display.passesEncoded - start.display.passesEncoded == (submitted - redrawn) * 3 + redrawn)
        #expect(end.display.surfaceMismatches == start.display.surfaceMismatches)
        await offscreen.player.shutdown()
    }

    /// A Metal 4 segment in the Frame Graph (docs/architecture/modules.md#metal): the display samples its pool's
    /// surfaces in place, as it does a decoder's.
    @Test("Frame Graph: a Metal 4 segment's outputs reach the display zero-copy, no allocation in the steady state")
    func frameGraph() async throws {
        let offscreen = try await Offscreen(Self.fixture, frameNodes: [InvertFilterType()])
        #expect(await offscreen.warmUp(), "Warmed up: the segment's and the decoder's surfaces are reused")
        let (start, end) = try await offscreen.interval()
        try expectSteadyState(start, end, of: offscreen)
        #expect(end.display.surfaceMismatches == start.display.surfaceMismatches)
        let segments = offscreen.player.api.statistics.frameSegments
        #expect(segments.map(\.runtime) == ["metal4"])
        #expect(segments.first?.bypassReason == nil)
        #expect((segments.first?.outputFrames ?? 0) > 0)
        await offscreen.player.shutdown()
    }

    /// `render.scale=auto` takes FlowEffects' first scaler, in the light `auto` picks.
    @Test("Scaler: a sampler, it runs as the fetch of the pass after the light pass")
    func scaler() async throws {
        let offscreen = try await Offscreen(Self.fixture, scale: "auto")
        #expect(offscreen.player.api.value(of: .renderScalers).first == "lanczos")
        #expect(await offscreen.wait { $0.framesPresented >= 1 })
        let (start, end) = try await offscreen.interval()
        #expect(offscreen.player.api.statistics.planPassCount == 2)
        let submitted = end.display.framesSubmitted - start.display.framesSubmitted
        #expect(submitted > 0)
        #expect(end.display.passesEncoded - start.display.passesEncoded == submitted * 2)
        await offscreen.player.shutdown()
    }

    @Test("Paused and ended: nothing renders, submits, or allocates (PERF-04)")
    func idle() async throws {
        let offscreen = try await Offscreen(Self.fixture)
        #expect(await offscreen.wait { $0.framesPresented >= 5 })
        try await offscreen.player.api.execute(.pause)
        // Lets the in-flight frame complete.
        try await Task.sleep(for: .milliseconds(200))
        try await expectIdle(offscreen.interval(), "paused")

        try await offscreen.player.api.execute(.play)
        #expect(await offscreen.wait { $0.ended })
        try await Task.sleep(for: .milliseconds(200))
        try await expectIdle(offscreen.interval(), "ended")
        await offscreen.player.shutdown()
    }

    /// The connection outlives the media; unloading it gives the decoder's surfaces back (docs/architecture/rendering.md#displayruntime).
    @Test("Stopped: no decoded surface stays in the texture cache")
    func stopReleasesSurfaces() async throws {
        let offscreen = try await Offscreen(Self.fixture)
        #expect(await offscreen.wait { $0.framesPresented >= 5 })
        #expect(try offscreen.sample.display.decodedSurfaces > 0)
        try await offscreen.player.api.execute(.stop)
        let display = try offscreen.sample.display
        #expect(display.decodedSurfaces == 0 && display.decodedSurfaceBytes == 0)
        await offscreen.player.shutdown()
    }

    /// Zero-copy steady state from `start` to `end` (docs/benchmark.md#zero-copy). VideoToolbox's pool may add a surface
    /// after the warm-up (seen under load), so a texture may be made only for a surface new to the cache. One seen before
    /// that misses (evicted or never reused) keeps the count, so misses must equal the growth. The growth cap (frames the
    /// GPU may still hold) and `decodedSurfaceLimit` are heuristic bounds that catch a pool growing without end.
    /// A sample is not atomic: one taken between a miss and the cache size update reads them apart.
    func expectSteadyState(_ start: Sample, _ end: Sample, of offscreen: Offscreen, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let counters = end.counters - start.counters
        #expect(counters.cpuPixelAccess == 0, sourceLocation: sourceLocation)
        #expect(counters.gpuCopy == 0, sourceLocation: sourceLocation)
        let grown = end.display.decodedSurfaces - start.display.decodedSurfaces
        #expect(Int(counters.poolMiss) == grown, "Only new pool surfaces miss", sourceLocation: sourceLocation)
        let pixelFormat = try #require(offscreen.player.api.statistics.video.flatMap { VideoPixelFormat(name: $0.pixelFormat) }, sourceLocation: sourceLocation)
        #expect(
            counters.surfaceAlloc == counters.poolMiss * UInt64(pixelFormat.planeLayout.planeCount),
            "A texture per plane of each new surface",
            sourceLocation: sourceLocation
        )
        #expect(grown <= Metal4DisplayRuntime.maxFramesInFlight, sourceLocation: sourceLocation)
        #expect(try end.display.maxDecodedSurfaces <= offscreen.decodedSurfaceLimit, sourceLocation: sourceLocation)
    }

    func expectIdle(_ interval: (Sample, Sample), _ state: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let (start, end) = interval
        #expect((end.counters - start.counters).isZero, "\(state): \(end.counters - start.counters)", sourceLocation: sourceLocation)
        #expect(end.presenter.vsyncs == start.presenter.vsyncs, "\(state): vsyncs", sourceLocation: sourceLocation)
        #expect(end.display.framesSubmitted == start.display.framesSubmitted, "\(state): submits", sourceLocation: sourceLocation)
    }
}

/// Entries of `InvertFilterNode`, which the Metal 4 runtime runs in the Frame Graph.
struct InvertFilterType: NodeType {
    let id = "test.invert"
    let title: LocalizedStringResource = "Invert"
    let runtime = Metal4DisplayRuntime.runtimeID
    let parameters: [NodeParameter] = []

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        try [InvertFilterNode()]
    }
}
