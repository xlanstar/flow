import CoreVideo
import FlowComponents
import FlowController
import FlowDiagnostics
import FlowEngine
import FlowExternal
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import IOSurface
import Testing

/// `Modules/External/TestModules/SyntheticModule.c` as a `.flowmodule` bundle in a temporary directory, built and signed
/// as authors' tools do; removed on deinit.
final class SyntheticModuleBundle {
    static let id = "com.example.synthetic"
    static let sources = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../Modules/External/TestModules").standardizedFileURL
    static let include = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../ModuleSDK/Sources/FlowModuleABI/include").standardizedFileURL
    static let invertShader = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../Modules/Metal/Shaders/Invert.metal").standardizedFileURL
    static let blendShader = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../Modules/Metal/Shaders/Blend.metal").standardizedFileURL
    static let samplerShader = sources.appending(path: "InvertSample.metal")

    let root = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)

    /// - Parameters:
    ///   - nodes: Also SyntheticNode.m's Display Graph nodes but probe (`TEST_NODE`, `TEST_NO_PROBE`), with FlowMetal's
    ///     Invert.metal and Blend.metal, and InvertSample.metal, as Contents/Resources/Invert.metallib.
    ///   - sampler: With `nodes`, its sampler too (else `TEST_NO_SAMPLER`).
    ///   - defines: More of SyntheticModule.c's defines.
    init(nodes: Bool = false, sampler: Bool = false, defines: [String] = []) async throws {
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let manifest = ["id": Self.id, "name": "Synthetic", "version": "1.0.0", "abi": 0] as [String: Any]
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appending(path: "Contents/flowmodule.json"))
        let binary = root.appending(path: "Contents/MacOS/Module.dylib")
        var arguments = [
            "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0", "-std=c11", "-O2", "-I", Self.include.path,
            "-framework", "CoreVideo", "-framework", "CoreFoundation", "-o", binary.path,
            Self.sources.appending(path: "SyntheticModule.c").path,
        ]
        if nodes {
            arguments += ["-DTEST_NODE", "-DTEST_NO_PROBE", "-fobjc-arc", "-framework", "Foundation", "-framework", "Metal"]
            if !sampler { arguments.append("-DTEST_NO_SAMPLER") }
            arguments += defines.map { "-D\($0)" }
            arguments.append(Self.sources.appending(path: "SyntheticNode.m").path)
        }
        try await Self.run("clang", arguments)
        try await Self.run("codesign", ["--force", "--sign", "-", binary.path])
        if nodes {
            let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let library = resources.appending(path: "Invert.metallib").path
            try await Self.run("metal", ["-std=metal4.0", "-o", library, Self.invertShader.path, Self.blendShader.path, Self.samplerShader.path])
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// The module as `FlowModules.external()` lists one given with `--module`.
    var entry: ModuleEntry {
        get throws {
            let module = try #require(InstalledModules(directory: root.appending(path: "Installed Modules")).modules(development: [root]).first)
            return ModuleEntry(id: module.id, name: module.name, isFirstParty: false, make: module.make)
        }
    }

    /// Awaits the tool rather than blocking: the suites share the main actor, so a blocking build delays the others'
    /// playback past their checks.
    private static func run(_ tool: String, _ arguments: [String]) async throws {
        let errors = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).log")
        try #require(FileManager.default.createFile(atPath: errors.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: errors) }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments
        process.standardError = try FileHandle(forWritingTo: errors)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        let output = try String(decoding: Data(contentsOf: errors), as: UTF8.self)
        try #require(process.terminationStatus == 0, "\(tool): \(output)")
    }
}

/// A third-party module loaded over the C ABI (docs/architecture/modules.md#external-modules) plays as built-in ones do.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ExternalModuleTests {
    /// Source, demuxer, and video decoder from the module: IOSurface-backed frames in order, an exact seek, the end.
    @Test func playsThroughTheModulesDemuxerAndDecoder() async throws {
        let module = try await SyntheticModuleBundle()
        let harness = try Harness(audio: false, modules: [module.entry])
        let session = harness.session
        try await session.attach(PresentationSurface(NSObject()))
        try await harness.player.execute(.load, LoadRequest(#require(URL(string: "test://long")), paused: true))
        #expect(session.activeComponents.mediaSource == "com.example.synthetic.source")
        #expect(session.activeComponents.demuxer == "com.example.synthetic.demuxer")
        #expect(session.activeComponents.videoDecoder == "com.example.synthetic.video")
        #expect(await harness.wait { harness.rendered.last?.pts == .zero })

        // Before the seek: read after it, the seek's own frame may already be drawn.
        let generation = try #require(harness.rendered.last?.generation)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(value: 12, timescale: 25), mode: .exact))
        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        let played = harness.rendered.filter { $0.generation > generation }
        #expect(played.first?.pts == MediaTime(value: 12, timescale: 25))
        #expect(played.last?.pts == MediaTime(value: 24, timescale: 25))
        #expect(played.map(\.pts) == played.map(\.pts).sorted())
        #expect(harness.rendered.allSatisfy { $0.surfaceID != nil && $0.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange })
        #expect(harness.rendered.allSatisfy { $0.size == PixelSize(width: 64, height: 48) })
        await session.shutdown()
    }

    /// The module's property is the player's while the module is active, normalized as its descriptor says.
    @Test func propertyLastsAsLongAsTheModule() async throws {
        let module = try await SyntheticModuleBundle()
        let harness = try Harness(audio: false, modules: [module.entry])
        let name = "com.example.synthetic.strength"
        #expect(harness.player.value(ofProperty: name) == .double(40))
        try harness.player.set(property: name, to: .double(150))
        #expect(harness.player.value(ofProperty: name) == .double(100))
        try harness.host.setEnabled(false, module: SyntheticModuleBundle.id)
        #expect(harness.player.value(ofProperty: name) == nil)
        await harness.session.shutdown()
    }

    /// The module's `invert` draws what the built-in `InvertNode` draws; disabled, the module leaves the plan as it was
    /// without nodes.
    @Test(.requiresMetal4) func nodeDrawsAsInvertNode() async throws {
        let module = try await SyntheticModuleBundle(nodes: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: false)
        let plain = try #require(player.session.displayPlan)
        #expect(player.nodes.isEmpty)

        // The same id: plans name their nodes.
        let builtIn = try InvertNode(id: "com.example.synthetic.invert")
        try player.registrar.register(builtIn)
        let expected = try await player.picture(running: builtIn.descriptor.id)
        let invertPlan = player.session.displayPlan
        try player.registrar.unregister(builtIn)
        #expect(await player.harness.wait { player.session.displayPlan == plain })

        try player.harness.host.setEnabled(true, module: SyntheticModuleBundle.id)
        let drawn = try await player.picture(running: builtIn.descriptor.id)
        #expect(player.session.displayPlan == invertPlan)
        #expect(drawn.count == expected.count)
        #expect(zip(drawn, expected).count { $0 != $1 } == 0)
        #expect(zip(drawn, player.plainPicture).count { $0 != $1 } > 0)

        try player.harness.host.setEnabled(false, module: SyntheticModuleBundle.id)
        #expect(await player.harness.wait { player.session.displayPlan == plain && player.nodes.isEmpty })
        await player.session.shutdown()
    }

    /// An entry of the module's node type runs the nodes its `make` adds through the adapter, off the main thread; another
    /// `passes` makes it again.
    @Test(.requiresMetal4) func nodeTypeEntryRunsItsNodes() async throws {
        let module = try await SyntheticModuleBundle(nodes: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: true)
        let type = "com.example.synthetic.inversion"
        let running = { (count: Int) in
            player.nodes.count { node in
                guard case .display(hook: "main"?, entry: 0?) = node.position else { return false }
                return node.type == type && node.id == type && node.pass != nil
            } == count
        }
        try player.harness.player.set(.renderDisplayNodes, to: [["type": .string(type), "bypass": .bool(false), "passes": .int(2)]])
        #expect(await player.harness.wait { running(2) })
        try player.harness.player.set(.renderDisplayNodes, to: [["type": .string(type), "bypass": .bool(false), "passes": .int(3)]])
        #expect(await player.harness.wait { running(3) })
        await player.session.shutdown()
    }

    /// An entry of the module's Frame Graph type runs the node its `make` adds in Flow's Metal 4 segment.
    @Test(.requiresMetal4) func frameNodeTypeEntryRunsInASegment() async throws {
        let module = try await SyntheticModuleBundle(nodes: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: true)
        let type = "com.example.synthetic.frame-inversion"
        try player.harness.player.set(.renderFrameNodes, to: [["type": .string(type)]])
        let running = PlayerStatistics.NodeStatus(id: "com.example.synthetic.frame-invert", position: .frame(entry: 0), type: type, segment: 0)
        #expect(await player.harness.wait { player.nodes.contains(running) })
        #expect(player.harness.player.statistics.frameSegments.map(\.runtime) == ["metal4"])
        await player.session.shutdown()
    }

    /// The module's interpolator doubles the video's 30 fps through the player: its window and rate reach Flow's segment, whose
    /// outputs the core's checks accept to the end of the file.
    @Test(.requiresMetal4) func interpolatingNodeRaisesTheFrameRate() async throws {
        let module = try await SyntheticModuleBundle(nodes: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: true)
        let harness = player.harness
        try harness.player.set(.renderFrameNodes, to: [["type": .string("com.example.synthetic.frame-blend")]])
        #expect(await harness.wait { harness.player.statistics.frameSegments.first?.frameRate == FrameRate(60) })
        try await harness.player.execute(.play)
        #expect(await harness.wait { player.session.state == .ended })
        let segments = harness.player.statistics.frameSegments
        #expect(segments.map(\.nodes) == [["com.example.synthetic.frame-blend"]])
        #expect(segments.first.map { $0.bypassReason == nil && $0.outputFrames > 0 } == true, "\(segments)")
        await player.session.shutdown()
    }

    /// The module's sampler at `scaled` is linked into the display pass as the fetch of the pass after `scale`: with the
    /// module's `invert` at `main` it inverts the picture back to the plain one.
    @Test(.requiresMetal4) func samplerRunsInTheDisplayPass() async throws {
        let module = try await SyntheticModuleBundle(nodes: true, sampler: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: false)
        try player.harness.host.setEnabled(true, module: SyntheticModuleBundle.id)
        let sampler = "com.example.synthetic.sampler"
        let drawn = try await player.picture(running: sampler)
        let status = try #require(player.nodes.first { $0.id == sampler })
        #expect(status.position == .display(hook: "scaled", entry: nil) && status.type == nil)
        #expect(player.nodes.contains { $0.id == "com.example.synthetic.invert" && $0.pass != nil })
        #expect(drawn.count == player.plainPicture.count)
        #expect(zip(drawn, player.plainPicture).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        await player.session.shutdown()
    }

    /// A node whose `prepare` fails is left out alone: the built-in `InvertNode` and the module's other nodes stay in the
    /// plan, and the statistics give the reason.
    @Test(.requiresMetal4) func failedPrepareLeavesOnlyThatNodeOut() async throws {
        let module = try await SyntheticModuleBundle(nodes: true)
        let player = try await OffscreenNodePlayer(module: module, enabled: true, nodes: [InvertNode(id: "flow-invert")])
        let running = ["flow-invert", "com.example.synthetic.invert"]
        #expect(await player.harness.wait { running.allSatisfy { id in player.nodes.contains { $0.id == id && $0.pass != nil } } })
        let broken = player.nodes.first { $0.id == "com.example.synthetic.broken" }
        #expect(broken?.pass == nil)
        #expect(broken?.skippedReason == "configure failed: prepare failed: broken on purpose (failed)")
        await player.session.shutdown()
    }

    /// A sampler whose library lacks its function is left out at `prepare`, as a node whose `prepare` fails: the
    /// pipeline the others run does not fail to link it.
    @Test(.requiresMetal4) func samplerWithoutItsFunctionLeavesOnlyItOut() async throws {
        let module = try await SyntheticModuleBundle(nodes: true, sampler: true, defines: ["TEST_SAMPLER_NO_FUNCTION"])
        let player = try await OffscreenNodePlayer(module: module, enabled: true, nodes: [InvertNode(id: "flow-invert")])
        let running = ["flow-invert", "com.example.synthetic.invert"]
        #expect(await player.harness.wait { running.allSatisfy { id in player.nodes.contains { $0.id == id && $0.pass != nil } } })
        let sampler = player.nodes.first { $0.id == "com.example.synthetic.sampler" }
        #expect(sampler?.pass == nil)
        #expect(sampler?.skippedReason == "configure failed: prepare failed: the library has no function flow_no_such_sample (failed)")
        await player.session.shutdown()
    }
}

/// `h264-video-only.mp4` paused on its first frame, drawn offscreen by the Metal module without dither, with the
/// synthetic module's nodes and `nodes` registered after it.
@MainActor
private final class OffscreenNodePlayer {
    let harness: Harness
    let surface = OffscreenSurface(size: PixelSize(width: 320, height: 180))
    /// Registers what the test adds, after every module.
    let registrar: ComponentRegistrar
    /// The first frame drawn, without nodes if the module started disabled.
    private(set) var plainPicture: [UInt8] = []

    var session: PlayerSession { harness.session }
    var nodes: [PlayerStatistics.NodeStatus] { harness.player.statistics.nodes }

    init(module: SyntheticModuleBundle, enabled: Bool, nodes: [any RenderNode] = []) async throws {
        harness = try Harness(display: false, audio: false, modules: [ModuleEntry(MetalModule.self), module.entry])
        if !enabled { try harness.host.setEnabled(false, module: SyntheticModuleBundle.id) }
        let owner = RegistrationOwner(id: "test")
        harness.store.add(owner)
        registrar = harness.store.makeRegistrar(owner: owner)
        try registrar.register(OffscreenPresenterFactory())
        for node in nodes {
            try registrar.register(node)
        }
        try harness.player.set(.renderDither, to: "no")
        try await session.attach(surface.presentationSurface)
        try await harness.player.execute(.load, LoadRequest(Fixtures.url("h264-video-only.mp4"), paused: true))
        try #require(await harness.wait { (harness.player.statistics.display?.framesSubmitted ?? 0) > 0 })
        plainPicture = try picture()
    }

    /// The paused frame once drawn with `id`'s pass.
    func picture(running id: String) async throws -> [UInt8] {
        try #require(await harness.wait {
            let statistics = harness.player.statistics
            return statistics.nodes.contains { $0.id == id && $0.pass != nil }
                && statistics.display?.lastPassCount == statistics.planPassCount
        })
        return try picture()
    }

    /// The BGRA rows of the target drawn last, once the GPU finished it.
    private func picture() throws -> [UInt8] {
        let presenter = try #require(surface.presenter)
        try #require(presenter.waitUntilIdle())
        let target = try #require(presenter.lastSurface as? IOSurface)
        try #require(target.pixelFormat == kCVPixelFormatType_32BGRA)
        target.lock(options: .readOnly, seed: nil)
        defer { target.unlock(options: .readOnly, seed: nil) }
        var bytes: [UInt8] = []
        for row in 0..<target.height {
            let start = target.baseAddress.advanced(by: row * target.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            bytes += UnsafeBufferPointer(start: start, count: target.width * 4)
        }
        return bytes
    }
}
