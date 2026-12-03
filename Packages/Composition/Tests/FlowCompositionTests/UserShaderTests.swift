@_spi(Benchmark) @testable import FlowComposition
@testable import FlowUserShaders
import FlowComponents
import FlowController
import FlowDiagnostics
import FlowEngine
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import IOSurface
import Testing

/// User shaders in the shipped player, end to end: a file in the module's storage, enabled by `render.user-shaders`
/// while playing, runs in the display plan on Metal 4 (docs/architecture/modules.md#usershaders).
@MainActor
@Suite(
    .serialized,
    .timeLimit(.minutes(1)),
    .requiresMetal4,
    // Its players would move the counters StructureTests reads.
    .disabled(if: FlowMetrics.isEnabled, "Runs without --traits Metrics")
)
struct UserShaderTests {
    static let invert = """
    //!PARAM strength
    //!TYPE DYNAMIC float
    1.0
    //!HOOK MAIN
    //!BIND HOOKED
    vec4 hook() { vec4 color = HOOKED_tex(HOOKED_pos); return vec4(mix(color.rgb, vec3(1.0) - color.rgb, strength), color.a); }
    """

    /// Hooks the RGB plane, which a Y'CbCr source does not have.
    static let rgbOnly = """
    //!HOOK RGB
    //!BIND HOOKED
    vec4 hook() { return HOOKED_tex(HOOKED_pos); }
    """

    @Test("Enabled while playing, a shader joins the plan without loading again; disabled, it leaves")
    func enableWhilePlaying() async throws {
        let storage = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderStorage-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storage) }
        let folder = storage.appending(path: UserShadersModule.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.invert.utf8).write(to: folder.appending(path: "invert.glsl"))
        try Data(Self.rgbOnly.utf8).write(to: folder.appending(path: "rgb.glsl"))

        // Compiled shaders stay in memory: tests leave the user's caches alone.
        let modules = FlowModules.all.map { entry in
            entry.id == UserShadersModule.id ? ModuleEntry(id: entry.id, name: entry.name, make: { UserShadersModule(cacheDirectory: nil) }) : entry
        }
        let player = try FlowPlayer(
            modules: modules,
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: ComponentKind.required,
            settingsDirectory: nil,
            moduleStorageDirectory: storage
        )
        player.register(OffscreenPresenterFactory())
        let surface = OffscreenSurface(size: PixelSize(width: 640, height: 360))
        try await player.attach(surface.presentationSurface)
        var loads = 0
        let events = player.api.onEvent { if case .fileLoaded = $0 { loads += 1 } }
        try await player.api.execute(.load, LoadRequest(Fixtures.url("h264-movtext.mp4")))
        #expect(await wait { player.api.statistics.planPassCount == 1 })

        try player.api.set(.renderUserShaders, to: ["invert.glsl", "rgb.glsl"])
        // The source pass, the shader at MAIN, then scaling; the RGB hook never fires.
        let userNodes = {
            player.api.statistics.nodes.filter { node in
                if case .display(_, .some) = node.position { true } else { false }
            }
        }
        #expect(await wait { player.api.statistics.planPassCount == 3 && userNodes().count == 2 })
        let presented = surface.presenter?.statistics.snapshot().framesPresented ?? 0
        #expect(await wait { (surface.presenter?.statistics.snapshot().framesPresented ?? 0) > presented + 5 })
        #expect(userNodes().map(\.position) == [.display(hook: "plane(rgb)", entry: 1), .display(hook: "main", entry: 0)])
        #expect(userNodes().map(\.pass) == [nil, 1])
        #expect(userNodes().first?.skippedReason == "nv12 has no rgb plane")
        #expect(userNodes().map(\.userShader) == ["rgb.glsl", "invert.glsl"])
        // Reading the statistics times each pass of the frames after it.
        #expect(await wait { (userNodes().last?.gpuFrames ?? 0) > 0 })
        #expect((userNodes().last?.gpuTime ?? 0) > 0)
        #expect(userNodes().last?.sharesPass == false)

        // A DYNAMIC parameter keeps the plan; frames go on.
        try player.api.set(PropertyKey<PropertyObject>.renderUserShaderOpts, to: ["strength": .double(0.5)])
        let afterOptions = presentedFrames(surface)
        #expect(await wait { presentedFrames(surface) > afterOptions + 5 })
        #expect(player.api.statistics.planPassCount == 3)

        // A seek keeps the shader running.
        try await player.api.execute(.seek, SeekRequest(to: MediaTime(seconds: 1)))
        let afterSeek = presentedFrames(surface)
        #expect(await wait { presentedFrames(surface) > afterSeek + 5 })
        #expect(player.api.statistics.planPassCount == 3)

        try player.api.set(.renderUserShaders, to: [])
        #expect(await wait { player.api.statistics.planPassCount == 1 })
        #expect(loads == 1)
        #expect(player.api.statistics.display?.gpuErrors == 0)
        _ = events
        await player.shutdown()
    }

    /// PIPE-04: a parameter takes effect on the next frame drawn; paused, the frame is drawn again with every pass, though
    /// subtitles let a redraw reuse the output before the overlay.
    @Test("A parameter set while paused redraws the frame with it, without loading or building again")
    func parameterTakesEffectAtOnce() async throws {
        let storage = FileManager.default.temporaryDirectory.appending(path: "FlowUserShaderStorage-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storage) }
        let folder = storage.appending(path: UserShadersModule.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.invert.utf8).write(to: folder.appending(path: "invert.glsl"))
        let modules = FlowModules.all.map { entry in
            entry.id == UserShadersModule.id ? ModuleEntry(id: entry.id, name: entry.name, make: { UserShadersModule(cacheDirectory: nil) }) : entry
        }
        let player = try FlowPlayer(
            modules: modules,
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: ComponentKind.required,
            settingsDirectory: nil,
            moduleStorageDirectory: storage
        )
        player.register(OffscreenPresenterFactory())
        let surface = OffscreenSurface(size: PixelSize(width: 640, height: 360))
        try player.api.set(.audioMute, to: true)
        try player.api.set(.renderDither, to: "no")
        try player.api.set(.renderUserShaders, to: ["invert.glsl"])
        try await player.attach(surface.presentationSurface)
        var loads = 0
        let events = player.api.onEvent { if case .fileLoaded = $0 { loads += 1 } }
        try await player.api.execute(.load, LoadRequest(Fixtures.url("h264-movtext.mp4"), paused: true))
        #expect(await wait { player.api.statistics.planPassCount == 3 && presentedFrames(surface) > 0 })
        // Lets a frame the GPU is still finishing, if any, complete before the read.
        try await Task.sleep(for: .milliseconds(50))
        let inverted = try ShaderImage(bgra: #require(surface.presenter?.lastSurface as? IOSurface))
        // The subtitle track's overlays: a redraw of the same frame could run only the passes after the kept output.
        #expect(player.api.statistics.planRedrawPassCount > 0)

        let presented = presentedFrames(surface)
        try player.api.set(PropertyKey<PropertyObject>.renderUserShaderOpts, to: ["strength": .double(0)])
        #expect(await wait { presentedFrames(surface) > presented })
        try await Task.sleep(for: .milliseconds(50))
        let plain = try ShaderImage(bgra: #require(surface.presenter?.lastSurface as? IOSurface))
        let difference = zip(inverted.codes, plain.codes).reduce(0) { sum, pair in
            (0..<3).reduce(sum) { sum, channel in sum + abs(Int(pair.0[channel]) - Int(pair.1[channel])) }
        }
        #expect(Double(difference) / Double(plain.codes.count * 3) > 20, "The redrawn frame is no longer inverted")
        #expect(player.api.statistics.planPassCount == 3)
        #expect(loads == 1)
        _ = events
        await player.shutdown()
    }

    private func presentedFrames(_ surface: OffscreenSurface) -> UInt64 {
        surface.presenter?.statistics.snapshot().framesPresented ?? 0
    }

    private func wait(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
