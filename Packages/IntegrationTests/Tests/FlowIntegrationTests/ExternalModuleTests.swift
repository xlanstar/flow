import CoreVideo
import FlowController
import FlowEngine
import FlowExternal
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// `Modules/External/TestModules/SyntheticModule.c` as a `.flowmodule` bundle in a temporary directory, built and signed
/// as authors' tools do; removed on deinit.
final class SyntheticModuleBundle {
    static let source = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../Modules/External/TestModules/SyntheticModule.c").standardizedFileURL
    static let include = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../ModuleSDK/Sources/FlowModuleABI/include").standardizedFileURL

    let root = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)

    init() throws {
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let manifest = ["id": "com.example.synthetic", "name": "Synthetic", "version": "1.0.0", "abi": 0] as [String: Any]
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appending(path: "Contents/flowmodule.json"))
        let binary = root.appending(path: "Contents/MacOS/Module.dylib")
        try Self.run("clang", [
            "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0", "-std=c11", "-O2", "-I", Self.include.path,
            "-framework", "CoreVideo", "-framework", "CoreFoundation", "-o", binary.path, Self.source.path,
        ])
        try Self.run("codesign", ["--force", "--sign", "-", binary.path])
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

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(tool): \(output)")
    }
}

/// A third-party module loaded over the C ABI (docs/architecture/modules.md#外部模組) plays as built-in ones do.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ExternalModuleTests {
    /// Source, demuxer, and video decoder from the module: IOSurface-backed frames in order, an exact seek, the end.
    @Test func playsThroughTheModulesDemuxerAndDecoder() async throws {
        let module = try SyntheticModuleBundle()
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
}
