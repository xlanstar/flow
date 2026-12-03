@_spi(Benchmark) @testable import FlowComposition
@testable import FlowVapourSynth
import FlowComponents
import FlowDiagnostics
import FlowEngine
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleUI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

/// Why the VapourSynth tests are skipped: the module finds no install (`brew install vapoursynth`).
let vapourSynthMissing: String? = {
    do throws(VapourSynthUnavailable) {
        _ = try VapourSynthLocator().locate()
        return nil
    } catch {
        return error.description
    }
}()

/// VapourSynth in the shipped player (docs/architecture/modules.md#vapoursynth): a script imported through the Processing
/// page's importer runs in the Frame Graph ahead of Metal 4.
@MainActor
@Suite(
    .serialized,
    .timeLimit(.minutes(1)),
    .enabled(if: vapourSynthMissing == nil, Comment(rawValue: vapourSynthMissing ?? "")),
    .requiresMetal4,
    // Its player would move the counters StructureTests reads.
    .disabled(if: FlowMetrics.isEnabled, "Runs without --traits Metrics")
)
struct VapourSynthTests {
    @Test("A script imported for an entry runs in the Frame Graph while Metal 4 presents its frames")
    func importedScriptRuns() async throws {
        let storage = FileManager.default.temporaryDirectory.appending(path: "FlowVapourSynthStorage-\(UUID())", directoryHint: .isDirectory)
        let script = FileManager.default.temporaryDirectory.appending(path: "FlowVapourSynth-\(UUID())/invert.vpy")
        defer {
            try? FileManager.default.removeItem(at: storage)
            try? FileManager.default.removeItem(at: script.deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("video_in.std.Invert().set_output()".utf8).write(to: script)

        let player = try FlowPlayer(
            modules: FlowModules.all,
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

        let importer = try #require(player.moduleViews.fileImporter(nodeType: VapourSynthScriptType.typeID, parameter: "script"))
        #expect(try importer.importFile(script) == "invert.vpy")
        #expect(await wait {
            player.api.value(of: .renderNodeTypes).first { $0.id == VapourSynthScriptType.typeID }?.files["script"] == ["invert.vpy"]
        })
        try player.api.set(.renderFrameNodes, to: [["type": .string(VapourSynthScriptType.typeID), "script": .string("invert.vpy")]])
        try await player.api.execute(.load, LoadRequest(Fixtures.url("h264-movtext.mp4")))

        #expect(await wait { (player.api.statistics.frameSegments.first?.outputFrames ?? 0) > 10 })
        let presented = presentedFrames(surface)
        #expect(await wait { presentedFrames(surface) > presented + 5 })
        let statistics = player.api.statistics
        #expect(statistics.frameSegments.map(\.runtime) == ["vapoursynth"])
        #expect(statistics.frameSegments.first?.bypassReason == nil)
        #expect(statistics.video?.output?.pixelFormat != nil)
        #expect(statistics.display?.gpuErrors == 0)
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
