@testable import FlowVapourSynth
import CoreVideo
import Darwin
import FlowController
import FlowEngine
import FlowLibass
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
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

/// docs/architecture/modules.md#vapoursynth end to end: scripts in the module's storage, `vapoursynth.script` entries in
/// `render.frame-nodes`, and the real File, FFmpeg, VideoToolbox, and VapourSynth modules playing generated clips.
/// Frames are checked at `RenderLog.codePoint`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)), .enabled(if: vapourSynthMissing == nil, Comment(rawValue: vapourSynthMissing ?? "")))
final class VapourSynthTests {
    /// `codeLuma` of the frames of each clip played without nodes, by PTS in nanoseconds.
    static var plainLuma: [String: [Int64: Int]] = [:]

    let storage = FileManager.default.temporaryDirectory.appending(path: "FlowVapourSynthStorage-\(UUID())", directoryHint: .isDirectory)

    init() throws {
        let folder = storage.appending(path: VapourSynthModule.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, source) in Self.scripts {
            try Data(source.utf8).write(to: folder.appending(path: name))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: storage)
    }

    static func entry(_ script: String) -> PropertyObject {
        ["type": .string(VapourSynthScriptType.typeID), "script": .string(script)]
    }

    /// A harness once its VapourSynth module found the install and listed the scripts, `scripts` in `render.frame-nodes`.
    func harness(
        _ scripts: [String], modules: [ModuleEntry] = [], configure: (inout EngineConfiguration) -> Void = { _ in }
    ) async throws -> Harness {
        let harness = Harness(modules: modules + [ModuleEntry(VapourSynthModule.self)], moduleStorage: storage, configure: configure)
        try #require(await harness.wait {
            harness.player.value(of: .renderNodeTypes).contains { $0.id == VapourSynthScriptType.typeID && $0.files["script"]?.isEmpty == false }
        })
        try harness.player.set(.renderFrameNodes, to: scripts.map(Self.entry))
        return harness
    }

    func plainLuma(_ fixture: String) async throws -> [Int64: Int] {
        if let known = Self.plainLuma[fixture] { return known }
        let harness = Harness()
        try await harness.load(fixture)
        try #require(await harness.wait { harness.session.state == .ended })
        await harness.session.shutdown()
        let luma = Dictionary(harness.rendered.compactMap { entry in entry.codeLuma.map { (entry.pts.nanoseconds, $0) } }) { first, _ in first }
        Self.plainLuma[fixture] = luma
        return luma
    }

    /// The first frame rendered of a generation after `generation`, once there is one.
    func firstFrame(after generation: UInt32, _ harness: Harness) async -> RenderLog.Entry? {
        _ = await harness.wait { harness.rendered.contains { $0.generation > generation } }
        return harness.rendered.first { $0.generation > generation }
    }

    static let lastFrame = MediaTime(value: 59, timescale: 30)
    static let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static let yuv420p = VideoPixelFormat.yuv420p.cvPixelFormat(range: .limited)

    @Test func invertsEveryFrame() async throws {
        let plain = try await plainLuma("h264-aac.mp4")
        let harness = try await harness(["invert.vpy"])
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.allSatisfy { $0.surfaceID != nil }, "IOSurface-backed: the segment's own pool")
        #expect(rendered.allSatisfy { $0.pixelFormat == Self.yuv420p }, "The segment's three-plane output")
        let compared = rendered.compactMap { entry in plain[entry.pts.nanoseconds].map { (entry, $0) } }
        #expect(compared.count >= 55)
        for (entry, original) in compared {
            #expect(entry.codeLuma == 255 - original, "at \(entry.pts.seconds) s")
        }
        #expect(rendered.last?.pts == Self.lastFrame)

        let statistics = harness.player.statistics
        let segment = try #require(statistics.frameSegments.first)
        #expect(statistics.frameSegments.count == 1)
        #expect(segment.runtime == "vapoursynth" && segment.nodes == ["vapoursynth.script"] && segment.bypassReason == nil)
        #expect(segment.outputFrames >= 60 && segment.time > 0)
        #expect(statistics.nodes == [PlayerStatistics.NodeStatus(id: "vapoursynth.script", position: .frame(entry: 0), type: "vapoursynth.script", segment: 0)])
        #expect(try #require(harness.outputs.last).audiblePulls.load(ordering: .relaxed) > 10, "Audio plays along")
        await harness.session.shutdown()
    }

    /// RGB reaches the display as G, B, R planes, every frame.
    @Test func showsRGBAsGBR() async throws {
        let harness = try await harness(["rgb.vpy"])
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.count >= 55)
        #expect(rendered.allSatisfy { $0.pixelFormat == VideoPixelFormat.gbrp.cvPixelFormat(range: .full) && $0.codeLuma == 200 })
        #expect(rendered.last?.pts == Self.lastFrame)
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == nil)
        await harness.session.shutdown()
    }

    /// Keyframe and exact seeks land on the script's output, a frame step shows its next and previous outputs, and the
    /// generation plays to the end of the file.
    @Test func seeksStepsAndEnds() async throws {
        let plain = try await plainLuma("h264-aac.mp4")
        let harness = try await harness(["invert.vpy"])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.2 })

        // Keyframes every 15 frames: 1.2 s lands on 1.0 s.
        var generation = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .keyframe))
        let keyframe = try #require(await firstFrame(after: generation, harness))
        #expect(keyframe.pts == MediaTime(seconds: 1))
        #expect(keyframe.codeLuma.map { 255 - $0 } == plain[MediaTime(seconds: 1).nanoseconds])

        generation = keyframe.generation
        let target = MediaTime(value: 22, timescale: 30)
        try await harness.player.execute(.seek, SeekRequest(to: target, mode: .exact))
        let exact = try #require(await firstFrame(after: generation, harness))
        #expect(exact.pts == target)
        #expect(exact.codeLuma.map { 255 - $0 } == plain[target.nanoseconds])

        try await harness.player.execute(.pause)
        #expect(await harness.wait { session.state == .paused })
        let shown = try #require(harness.rendered.last)
        let next = shown.pts + MediaTime(value: 1, timescale: 30)
        try await harness.player.execute(.frameStep, FrameStepRequest.forward)
        #expect(await harness.wait { harness.rendered.last?.pts == next })
        #expect(harness.rendered.last?.codeLuma.map { 255 - $0 } == plain[next.nanoseconds])
        try await harness.player.execute(.frameStep, FrameStepRequest.backward)
        #expect(await harness.wait { harness.rendered.last?.pts == shown.pts })
        #expect(harness.rendered.last?.codeLuma == shown.codeLuma)

        try await harness.player.execute(.play)
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.events.last == .endFile(.endOfFile))
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        #expect(harness.rendered.allSatisfy { $0.pixelFormat == Self.yuv420p })
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == nil)
        await session.shutdown()
    }

    /// Output times follow the script's rate from each generation's first frame, an exact seek included, and end with
    /// the input: video ends with the audio, at 2 s.
    @Test(arguments: retimings)
    func retimesAlongTheAudio(_ retiming: Retiming) async throws {
        let plain = try await plainLuma("h264-aac.mp4")
        let harness = try await harness([retiming.script])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.3 })
        let first = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        // A keyframe: the generation starts at 1 s, on every rate's grid.
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await firstFrame(after: first, harness)?.pts == MediaTime(seconds: 1))
        #expect(await harness.wait { session.state == .ended })

        let step = retiming.rate.frameDuration
        for entry in harness.rendered {
            // In 30ths: a nanosecond start would round the sum.
            let start = MediaTime(value: entry.generation > first ? 30 : 0, timescale: 30)
            let index = Int(((entry.pts - start).seconds / step.seconds).rounded())
            #expect(entry.pts == start + step * Int64(index), "\(entry.pts.seconds) s is on the \(retiming.rate) fps grid")
            let input = MediaTime(value: Int64(start.seconds * 30) + Int64(retiming.source(index)), timescale: 30)
            #expect(entry.codeLuma == plain[input.nanoseconds], "\(entry.pts.seconds) s shows input \(input.seconds) s")
        }
        let outputs = Int((2 * retiming.rate.perSecond).rounded(.up))
        #expect(harness.rendered.last?.pts == step * Int64(outputs - 1), "The last output before the input's end")
        let afterSeek = harness.rendered.filter { $0.generation > first }.count
        #expect(afterSeek >= outputs / 2 - 2, "Every output after the seek shows")
        #expect(harness.position > 1.9)
        #expect(try #require(harness.outputs.last).audiblePulls.load(ordering: .relaxed) > 20, "Audio plays along")
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == nil)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await session.shutdown()
    }

    /// Each field of the bobbed clips and each film frame of the telecined one in order, by the code
    /// (`scripts/make-fixtures.sh`, 16 + 8 × (N mod 25)) of the field or film frame each output shows.
    @Test(arguments: interlaced)
    func makesInterlacedClipsProgressive(_ clip: Interlaced) async throws {
        let harness = try await harness([clip.script])
        try await harness.load(clip.fixture)
        #expect(await harness.wait { harness.session.state == .ended })
        let rendered = harness.rendered
        let step = clip.rate.frameDuration
        for entry in rendered {
            let index = Int((entry.pts.seconds / step.seconds).rounded())
            #expect(entry.pts == step * Int64(index), "\(entry.pts.seconds) s is on the \(clip.rate) fps grid")
            let code = 16 + 8 * (index % 25)
            #expect(entry.codeLuma.map { abs($0 - code) <= 4 } == true, "output \(index): \(entry.codeLuma ?? -1), not \(code)")
        }
        #expect(rendered.last?.pts == step * Int64(clip.outputs - 1))
        #expect(rendered.count >= clip.outputs * 9 / 10)
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == nil)
        await harness.session.shutdown()
    }

    /// A script that fails to evaluate leaves its entry out with the traceback's message; the file plays as decoded.
    @Test func evaluationErrorLeavesTheEntryOut() async throws {
        let harness = try await harness(["raises.vpy"])
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.isEmpty)
        #expect(statistics.nodes.first?.skippedReason?.contains("flow test evaluation failure") == true)
        #expect(harness.rendered.allSatisfy { $0.pixelFormat == Self.nv12 })
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        await harness.session.shutdown()
    }

    /// A script that hangs while the load evaluates it is left out at `frameGraphFirstFrameTimeout`: the load goes on
    /// and the file plays as decoded.
    @Test func hungEvaluationAtLoadIsLeftOutAtTheLimit() async throws {
        let harness = try await harness(["hangs.vpy"]) { $0.frameGraphFirstFrameTimeout = 0.3 }
        let clock = ContinuousClock()
        let start = clock.now
        try await harness.load("h264-aac.mp4")
        #expect(clock.now - start < .seconds(1.2), "Not after the 1.5 s evaluation")
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        #expect(statistics.frameSegments.isEmpty)
        #expect(statistics.nodes.first?.skippedReason == "not built within 0.3 seconds")
        #expect(harness.rendered.allSatisfy { $0.pixelFormat == Self.nv12 })
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        await harness.session.shutdown()
    }

    /// A Python exception in a frame bypasses the segment: the decoder's frames go on from the position to the end.
    @Test func frameErrorBypassesTheSegment() async throws {
        let harness = try await harness(["fails-at-10.vpy"])
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .ended })
        let statistics = harness.player.statistics
        let reason = try #require(statistics.frameSegments.first?.bypassReason)
        #expect(reason.contains("flow test frame failure"))
        #expect(statistics.nodes.first?.skippedReason == reason)
        #expect(harness.rendered.contains { $0.pixelFormat == Self.yuv420p })
        #expect(harness.rendered.last?.pixelFormat == Self.nv12)
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await harness.session.shutdown()
    }

    /// A frame that takes longer than `frameGraphFrameTimeout` (1 s) bypasses the segment while VapourSynth still works
    /// on it.
    @Test func slowFrameBypassesTheSegment() async throws {
        let harness = try await harness(["slow-from-10.vpy"])
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.player.statistics.frameSegments.first?.bypassReason != nil })
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == "no frame within 1.0 seconds")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.rendered.last?.pixelFormat == Self.nv12)
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        await harness.session.shutdown()
    }

    /// A seek evaluates the script again; one that runs past `frameGraphFirstFrameTimeout` is bypassed at the limit, not
    /// when the evaluation returns.
    @Test func slowEvaluationAfterASeekBypassesAtTheLimit() async throws {
        let harness = try await harness(["slow-rebuild.vpy"]) { $0.frameGraphFirstFrameTimeout = 0.5 }
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.2 })
        let generation = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        let seek = ContinuousClock.now
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.wait { harness.player.statistics.frameSegments.first?.bypassReason != nil })
        #expect(ContinuousClock.now - seek < .seconds(2), "Bypassed at the limit, not after the 3 s evaluation")
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == "no frame within 0.5 seconds")
        let shown = try #require(await firstFrame(after: generation, harness))
        #expect(shown.pixelFormat == Self.nv12)
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        await harness.session.shutdown()
    }

    /// Adding the node while playing inverts from the position on; removing it shows the decoder's frames again.
    @Test func addAndRemoveWhilePlaying() async throws {
        let plain = try await plainLuma("h264-aac.mp4")
        let harness = try await harness([])
        let session = harness.session
        try await harness.load("h264-aac.mp4")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.2 })

        let before = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        try harness.player.set(.renderFrameNodes, to: [Self.entry("invert.vpy")])
        let added = try #require(await firstFrame(after: before, harness))
        #expect(added.pts > .zero, "From the position, not the start")
        #expect(added.codeLuma.map { 255 - $0 } == plain[added.pts.nanoseconds])
        #expect(await harness.wait { harness.position > 1 })

        try harness.player.set(.renderFrameNodes, to: [])
        #expect(await harness.wait { harness.player.statistics.frameSegments.isEmpty })
        let removed = try #require(await firstFrame(after: added.generation, harness))
        #expect(removed.pts >= MediaTime(seconds: 1), "The frame at the position")
        #expect(removed.pixelFormat == Self.nv12 && removed.codeLuma == plain[removed.pts.nanoseconds])
        #expect(await harness.wait { session.state == .ended })
        #expect(harness.rendered.last?.pts == Self.lastFrame)
        #expect(harness.runtime.renders.generationRegressions.load(ordering: .relaxed) == 0)
        await session.shutdown()
    }

    /// Starting Python sets `LC_CTYPE` from the environment, nothing else: numbers still parse, and libass still draws
    /// each ASS event with its attached font, over the script's frames.
    @Test func subtitlesAndInputAfterPythonStarts() async throws {
        let harness = try await harness(["invert.vpy"], modules: [ModuleEntry(LibassModule.self)])
        let session = harness.session
        try await harness.load("h264-subtitles.mkv")
        #expect(session.activeComponents.subtitleRenderer == "libass")
        #expect(await harness.wait { session.state == .playing && harness.position > 0.3 })
        #expect(String(cString: setlocale(LC_NUMERIC, nil)) == "C", "What strtod and printf read")

        let generation = harness.runtime.renders.lastGeneration.load(ordering: .relaxed)
        try await harness.player.execute(#require(InputCommand(parsing: "seek 1.2 absolute exact")))
        #expect(await firstFrame(after: generation, harness)?.pts == MediaTime(seconds: 1.2))
        #expect(await harness.wait { session.state == .ended })

        let cues = [(0.2, 0.6), (0.9, 1.3), (1.5, 1.9)]
        let drawn = harness.rendered.filter { $0.overlay != nil }
        let frame = 1.0 / 30
        #expect(drawn.contains { $0.pts.seconds >= 1.2 - frame && $0.pts.seconds < 1.3 }, "Second line")
        #expect(drawn.contains { $0.pts.seconds >= 1.5 - frame && $0.pts.seconds < 1.9 }, "Third")
        for entry in drawn {
            let pts = entry.pts.seconds
            #expect(cues.contains { pts >= $0.0 - 2 * frame && pts < $0.1 + frame }, "overlay at \(pts)")
        }
        #expect(harness.player.statistics.frameSegments.first?.bypassReason == nil)
        #expect(harness.rendered.allSatisfy { $0.pixelFormat == Self.yuv420p })
        await session.shutdown()
    }
}

/// The scripts the tests import, and the arguments of the parameterized ones.
extension VapourSynthTests {
    static let scripts = [
        "invert.vpy": "video_in.std.Invert().set_output()",
        // G is 200: plane 0 at the display.
        "rgb.vpy": "import vapoursynth as vs\nvideo_in.std.BlankClip(format=vs.RGB24, color=[10, 200, 30]).set_output()",
        "half-rate.vpy": "video_in.std.SelectEvery(cycle=2, offsets=0).set_output()",
        "double-rate.vpy": "import vapoursynth as vs\nvs.core.std.Interleave([video_in, video_in]).set_output()",
        "assume-24.vpy": "video_in.std.AssumeFPS(fpsnum=24, fpsden=1).set_output()",
        "bob-tff.vpy": "video_in.std.SeparateFields(tff=True).resize.Bicubic(height=video_in.height).set_output()",
        "bob-bff.vpy": "video_in.std.SeparateFields(tff=False).resize.Bicubic(height=video_in.height).set_output()",
        // One field of each film frame of the 3:2 pulldown (fields AA BBB CC DDD), the middle one of three.
        "ivtc.vpy": """
        fields = video_in.std.SeparateFields(tff=True)
        fields.std.SelectEvery(cycle=10, offsets=[0, 3, 5, 8]).resize.Bicubic(height=video_in.height).set_output()
        """,
        "raises.vpy": "raise RuntimeError('flow test evaluation failure')",
        // Shorter than the clip, so the evaluation ends before the test does.
        "hangs.vpy": "import time\ntime.sleep(1.5)\nvideo_in.set_output()",
        "fails-at-10.vpy": """
        def fail(n, f):
            if n >= 10:
                raise ValueError('flow test frame failure')
            return f
        video_in.std.ModifyFrame(video_in, fail).set_output()
        """,
        "slow-from-10.vpy": """
        import time
        def slow(n, f):
            if n >= 10:
                time.sleep(3)
            return f
        video_in.std.ModifyFrame(video_in, slow).set_output()
        """,
        // Every evaluation after the first, as after a seek, takes 3 s; Python's state outlives the environments.
        "slow-rebuild.vpy": """
        import builtins, time
        evaluations = getattr(builtins, 'flow_slow_rebuild', 0)
        builtins.flow_slow_rebuild = evaluations + 1
        if evaluations > 0:
            time.sleep(3)
        video_in.set_output()
        """,
    ]

    /// A script that changes the frame rate.
    struct Retiming: Sendable, CustomTestStringConvertible {
        var script: String
        var rate: FrameRate
        /// The input frame output `k` of a generation shows, counted from the generation's first.
        var source: @Sendable (Int) -> Int
        var testDescription: String { script }
    }

    nonisolated static let retimings = [
        Retiming(script: "half-rate.vpy", rate: FrameRate(15)) { $0 * 2 },
        Retiming(script: "double-rate.vpy", rate: FrameRate(60)) { $0 / 2 },
        Retiming(script: "assume-24.vpy", rate: FrameRate(24)) { $0 },
    ]

    /// An interlaced clip and the script that makes it progressive.
    struct Interlaced: Sendable, CustomTestStringConvertible {
        var fixture: String
        var script: String
        var rate: FrameRate
        var outputs: Int
        var testDescription: String { "\(script) on \(fixture)" }
    }

    nonisolated static let interlaced = [
        Interlaced(fixture: "h264-1080i-tff.mp4", script: "bob-tff.vpy", rate: FrameRate(60_000, 1001), outputs: 60),
        Interlaced(fixture: "h264-480i-bff.mp4", script: "bob-bff.vpy", rate: FrameRate(60_000, 1001), outputs: 60),
        Interlaced(fixture: "h264-480i-telecine.mp4", script: "ivtc.vpy", rate: FrameRate(24_000, 1001), outputs: 48),
    ]
}
