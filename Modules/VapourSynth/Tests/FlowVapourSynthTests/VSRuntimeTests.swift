@testable import FlowVapourSynth
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Synchronization
import Testing

// Serialized: segments share one evaluation queue, whose waits the rebuild tests time.
@Suite(.serialized, .enabled(if: (try? installedVapourSynth.get()) != nil, vapourSynthSkipReason))
struct VSRuntimeTests {
    let runtime: VSRuntime
    let passthrough = scriptNode("video_in.set_output()")

    init() throws {
        runtime = try VSRuntime(installation: installedVapourSynth.get().installation)
    }

    @Test(arguments: [
        (VideoPixelFormat.nv12, VideoPixelFormat.yuv420p), (.p010, .yuv420p10), (.nv16, .yuv422p), (.p410, .yuv444p10),
        (.yuv420p, .yuv420p), (.yuv422p10, .yuv422p10),
    ])
    func copiesEveryInputLayoutToThreePlanes(input: VideoPixelFormat, output: VideoPixelFormat) async throws {
        let source = try makeSource(input, count: 3)
        let segment = try runtime.makeSegment([passthrough], input: source, maxHeldFrames: 4)
        #expect(segment.spec == StreamSpec(
            size: source.spec.size, pixelFormat: output, color: .bt709, geometry: .identity, frameRate: FrameRate(30)
        ))
        let frames = try await drain(segment)
        #expect(frames.map(\.pts) == source.frames.map(\.pts))
        #expect(frames.map(\.duration) == source.frames.map(\.duration))
        for (index, frame) in frames.enumerated() {
            for plane in 0..<3 {
                let size = output.planeSize(plane, for: segment.spec.size)
                let expected = (0..<size.height).map { y in
                    (0..<size.width).map { x in sample(x, y, plane: plane, frame: index, bitDepth: input.bitDepth) }
                }
                #expect(try samples(of: frame.pixelBuffer, plane: plane) == expected, "frame \(index) plane \(plane)")
            }
        }
    }

    @Test func runsTheScriptOnTheFrames() async throws {
        let source = try makeSource(.yuv420p, count: 2)
        let segment = try runtime.makeSegment([scriptNode("video_in.std.Invert().set_output()")], input: source, maxHeldFrames: 2)
        let frame = try #require(try await segment.next())
        #expect(try samples(of: frame.pixelBuffer, plane: 0)[1][2] == 255 - sample(2, 1, plane: 0, frame: 0, bitDepth: 8))
    }

    /// Another module's node runs through the protocol alone.
    @Test func runsNodesOfOtherModules() async throws {
        let node = OtherModuleNode(script: VapourSynthScript(source: "video_in.std.Invert().set_output()", name: "other.py"))
        #expect(node.runtime == VSRuntime.runtimeID)
        let segment = try runtime.makeSegment([passthrough, node], input: makeSource(.yuv420p, count: 1), maxHeldFrames: 2)
        let frame = try #require(try await segment.next())
        #expect(try samples(of: frame.pixelBuffer, plane: 0)[1][2] == 255 - sample(2, 1, plane: 0, frame: 0, bitDepth: 8))
    }

    /// Scripts written for mpv, such as SVP's, read the input's rate as `container_fps`; 0 when it is variable.
    @Test(arguments: [(FrameRate(24_000, 1001) as FrameRate?, 24_000.0 / 1001), (nil, 0)])
    func setsMPVsContainerFPS(rate: FrameRate?, expected: Double) async throws {
        let source = try makeSource(.yuv420p, count: 1, frameRate: rate)
        // Shows the value as luma, scaled to stay within 8 bits.
        let script = "video_in.std.BlankClip(color=[round(container_fps * 2), 128, 128], fpsnum=30, fpsden=1).set_output()"
        let segment = try runtime.makeSegment([scriptNode(script)], input: source, maxHeldFrames: 2)
        let frame = try #require(try await segment.next())
        #expect(try samples(of: frame.pixelBuffer, plane: 0)[0][0] == Int((expected * 2).rounded()))
    }

    @Test func chainsNodesInOneGraphWithArguments() async throws {
        let source = try makeSource(.yuv420p, count: 2)
        let nodes = [
            scriptNode("video_in.std.Invert().set_output()"),
            scriptNode("video_in.std.BlankClip(color=[luma, 128, 128]).set_output()", arguments: ["luma": .integer(200)]),
        ]
        let segment = try runtime.makeSegment(nodes, input: source, maxHeldFrames: 2)
        let frames = try await drain(segment)
        #expect(frames.count == 2)
        #expect(try samples(of: frames[0].pixelBuffer, plane: 0)[0][0] == 200)
    }

    /// VapourSynth's R, G, B planes go to G, B, R; the output is full range with the identity matrix.
    @Test(arguments: [("RGB24", VideoPixelFormat.gbrp, [10, 20, 30]), ("RGB30", .gbrp10, [100, 600, 1000])])
    func outputsRGBAsGBR(format: String, layout: VideoPixelFormat, color: [Int]) async throws {
        let source = try makeSource(.nv12, count: 2)
        let script = "import vapoursynth as vs\nvideo_in.std.BlankClip(format=vs.\(format), color=\(color)).set_output()"
        let segment = try runtime.makeSegment([scriptNode(script)], input: source, maxHeldFrames: 2)
        var expectedColor = ColorInfo.bt709
        expectedColor.matrix = .identity
        expectedColor.range = .full
        #expect(segment.spec == StreamSpec(
            size: source.spec.size, pixelFormat: layout, color: expectedColor, geometry: .identity, frameRate: FrameRate(30)
        ))
        let frames = try await drain(segment)
        #expect(frames.count == 2)
        let (red, green, blue) = (color[0], color[1], color[2])
        for (plane, value) in [green, blue, red].enumerated() {
            let planeSamples = try samples(of: frames[0].pixelBuffer, plane: plane)
            #expect(planeSamples.allSatisfy { $0.allSatisfy { $0 == value } }, "plane \(plane)")
        }
        #expect(frames.allSatisfy { $0.color == expectedColor })
    }

    @Test func convertsOtherOutputFormats() async throws {
        let source = try makeSource(.nv12, count: 1)
        let toRGB = scriptNode("import vapoursynth as vs\nvideo_in.resize.Bicubic(format=vs.RGB27, matrix_in_s='709').set_output()")
        #expect(try runtime.makeSegment([toRGB], input: source, maxHeldFrames: 1).spec.pixelFormat == .gbrp10)
        // Floats until Flow has a float layout: white R, black G and B, as 12-bit.
        let floatRGB = scriptNode("import vapoursynth as vs\nvideo_in.std.BlankClip(format=vs.RGBS, color=[1.0, 0.0, 0.0]).set_output()")
        let float = try runtime.makeSegment([floatRGB], input: makeSource(.nv12, count: 1), maxHeldFrames: 1)
        #expect(float.spec.pixelFormat == .gbrp12)
        let frame = try #require(try await float.next())
        #expect(try [0, 1, 2].map { try samples(of: frame.pixelBuffer, plane: $0)[0][0] } == [0, 0, 4095])
        let toGray = scriptNode("import vapoursynth as vs\nvideo_in.std.ShufflePlanes(0, vs.GRAY).set_output()")
        let gray = try runtime.makeSegment([toGray], input: source, maxHeldFrames: 1)
        #expect(gray.spec.pixelFormat == .yuv420p)
        #expect(try await drain(gray).count == 1)
        let toFloat = scriptNode("import vapoursynth as vs\nvideo_in.resize.Point(format=vs.YUV420PS).set_output()")
        #expect(try runtime.makeSegment([toFloat], input: source, maxHeldFrames: 1).spec.pixelFormat == .yuv420p10)
    }

    @Test func retimesFromTheGenerationStart() async throws {
        let root = try makeSource(.nv12, count: 4)
        // Starts at 1 s, as after a seek.
        let start = MediaTime(value: 1, timescale: 1)
        let source = MockRootSource(spec: root.spec, frames: root.frames.map { frame in
            VideoFrame(pixelBuffer: frame.pixelBuffer, pts: start + frame.pts, duration: frame.duration, color: frame.color,
                       geometry: frame.geometry, generation: 3)
        })
        let segment = try runtime.makeSegment(
            [scriptNode("import vapoursynth as vs\nvs.core.std.Interleave([video_in, video_in]).set_output()")],
            input: source, maxHeldFrames: 8
        )
        #expect(segment.spec.frameRate == FrameRate(60))
        let frames = try await drain(segment)
        let duration = FrameRate(60).frameDuration
        #expect(frames.map(\.pts) == (0..<8).map { start + duration * Int64($0) })
        #expect(frames.allSatisfy { $0.duration == duration && $0.generation == 3 })
    }

    @Test func endsAnEmptyGeneration() async throws {
        let segment = try runtime.makeSegment([passthrough], input: makeSource(.nv12, count: 0), maxHeldFrames: 1)
        #expect(try await segment.next() == nil)
    }

    @Test func padsWithTheLastFrameAtTheEnd() async throws {
        // Each output averages its neighbors, so the last one asks for a frame past the end.
        let script = "import vapoursynth as vs\nvideo_in.std.AverageFrames([1, 1, 1]).set_output()"
        let segment = try runtime.makeSegment([scriptNode(script)], input: makeSource(.yuv420p, count: 3), maxHeldFrames: 3)
        #expect(try await drain(segment).count == 3)
    }

    /// The input window holds what the script's requests reach: the outputs requested ahead for one reading each input
    /// once, as many behind as ahead for a temporal filter.
    @Test(arguments: [0, 2, 5])
    func inputWindowFollowsTheRequests(radius: Int) async throws {
        let script = radius == 0 ? "video_in.set_output()" : "video_in.std.AverageFrames([1] * \(2 * radius + 1)).set_output()"
        let source = try makeSource(.yuv420p, count: 40)
        let segment = try runtime.makeSegment([scriptNode(script)], input: source, maxHeldFrames: 40)
        let made = try #require(segment as? VapourSynthSegment)
        #expect(try await drain(segment).map(\.pts) == source.frames.map(\.pts))
        let window = try #require(made.inputWindow)
        if radius == 0 {
            #expect(window == VapourSynthGraph.lookahead)
        } else {
            #expect((VapourSynthGraph.lookahead + 2 * radius...FrameExchange.maxInputWindow).contains(window))
        }
    }

    @Test func rebuildsTheGraphOnReset() async throws {
        let source = try makeSource(.nv12, count: 4)
        let segment = try runtime.makeSegment([passthrough], input: source, maxHeldFrames: 4)
        _ = try await segment.next()
        _ = try await segment.next()
        source.reset()
        segment.reset()
        let frames = try await drain(segment)
        #expect(frames.map(\.pts) == source.frames.map(\.pts))
    }

    /// The core resets the chain before its first generation too: the graph `makeSegment` evaluated serves it.
    @Test func firstGenerationKeepsTheGraphMakeSegmentEvaluated() async throws {
        let script = slowAfterFirstEvaluation(seconds: 1)
        let source = try makeSource(.nv12, count: 4)
        let segment = try runtime.makeSegment([scriptNode(script)], input: source, maxHeldFrames: 4)
        source.reset()
        segment.reset()
        let clock = ContinuousClock()
        let start = clock.now
        #expect(try await drain(segment).map(\.pts) == source.frames.map(\.pts))
        #expect(clock.now - start < .milliseconds(800), "Not evaluated again")
    }

    /// A script that sleeps for `seconds` on every evaluation after its first in this process.
    private func slowAfterFirstEvaluation(seconds: Int) -> String {
        let flag = "flow_evaluated_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        return """
        import builtins, time
        if getattr(builtins, '\(flag)', False):
            time.sleep(\(seconds))
        setattr(builtins, '\(flag)', True)
        video_in.set_output()
        """
    }

    /// The core bypasses a segment past its time limit by cancelling its `next()`, which must not wait for the script.
    @Test func cancelledRebuildReturnsBeforeTheEvaluation() async throws {
        let source = try makeSource(.nv12, count: 4)
        let segment = try runtime.makeSegment([scriptNode(slowAfterFirstEvaluation(seconds: 1))], input: source, maxHeldFrames: 4)
        _ = try await segment.next()
        source.reset()
        segment.reset()
        let clock = ContinuousClock()
        let start = clock.now
        let rebuild = Task { try await segment.next() }
        try await Task.sleep(for: .milliseconds(100))
        rebuild.cancel()
        await #expect(throws: CancellationError.self) { try await rebuild.value }
        #expect(clock.now - start < .milliseconds(800))
        // The next call evaluates again, after the abandoned evaluation.
        #expect(try await drain(segment).map(\.pts) == source.frames.map(\.pts))
    }

    /// Quick seeks cancel one rebuild after another: those still queued are dropped, so the last waits for at most the
    /// one running.
    @Test func cancelledRebuildsDoNotQueueUp() async throws {
        let source = try makeSource(.nv12, count: 4)
        let segment = try runtime.makeSegment([scriptNode(slowAfterFirstEvaluation(seconds: 1))], input: source, maxHeldFrames: 4)
        _ = try await segment.next()
        let clock = ContinuousClock()
        let start = clock.now
        for _ in 0..<3 {
            source.reset()
            segment.reset()
            let rebuild = Task { try await segment.next() }
            try await Task.sleep(for: .milliseconds(50))
            rebuild.cancel()
            _ = try? await rebuild.value
        }
        source.reset()
        segment.reset()
        #expect(try await drain(segment).map(\.pts) == source.frames.map(\.pts))
        #expect(clock.now - start < .milliseconds(2600), "The running evaluation and the last one, not four")
    }

    @Test func holdsAtMostMaxHeldFrames() async throws {
        let segment = try runtime.makeSegment([passthrough], input: makeSource(.nv12, count: 4), maxHeldFrames: 2)
        let held = Mutex<[VideoFrame]>([])
        for _ in 0..<2 {
            let frame = try #require(try await segment.next())
            held.withLock { $0.append(frame) }
        }
        let returned = Flag()
        let third = Task {
            defer { returned.value.store(true, ordering: .relaxed) }
            return try await segment.next()
        }
        try await Task.sleep(for: .milliseconds(50))
        let returnedWhileHeld = returned.value.load(ordering: .relaxed)
        #expect(!returnedWhileHeld)
        _ = held.withLock { $0.removeFirst() }
        #expect(try await third.value != nil)
    }

    @Test func reportsPythonExceptions() {
        let error = #expect(throws: VapourSynthError.self) {
            try runtime.makeSegment([scriptNode("raise ValueError('boom')", name: "boom.vpy")], input: makeSource(.nv12, count: 1),
                                    maxHeldFrames: 1)
        }
        guard case .script(name: "boom.vpy", let message)? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(message.contains("ValueError: boom"))
    }

    @Test func rejectsScriptsWithoutOutputOrWithVariableRate() {
        #expect(throws: VapourSynthError.noOutput(name: "test.vpy")) {
            try runtime.makeSegment([scriptNode("x = video_in")], input: makeSource(.nv12, count: 1), maxHeldFrames: 1)
        }
        let spliced = "import vapoursynth as vs\nvs.core.std.Splice([video_in, video_in.std.AssumeFPS(fpsnum=24)], mismatch=True).set_output()"
        #expect(throws: VapourSynthError.variableFrameRate) {
            try runtime.makeSegment([scriptNode(spliced)], input: makeSource(.nv12, count: 1), maxHeldFrames: 1)
        }
    }

    @Test func hasNoFramesWhileEvaluating() {
        let error = #expect(throws: VapourSynthError.self) {
            try runtime.makeSegment([scriptNode("video_in.get_frame(0)\nvideo_in.set_output()")], input: makeSource(.nv12, count: 1),
                                    maxHeldFrames: 1)
        }
        guard case .script(_, let message)? = error else { Issue.record("\(String(describing: error))"); return }
        #expect(message.contains("video_in has no frames while the script is evaluated"))
    }

    @Test func rejectsSizesVapourSynthCannotSubsample() {
        #expect(throws: VapourSynthError.self) {
            try runtime.makeSegment([passthrough], input: makeSource(.nv12, size: PixelSize(width: 63, height: 36), count: 1),
                                    maxHeldFrames: 1)
        }
    }

    @Test func rejectsNodesOfOtherRuntimes() {
        #expect(throws: VapourSynthError.foreignNode("mock")) {
            try runtime.makeSegment([MockShaderNode("mock")], input: makeSource(.nv12, count: 1), maxHeldFrames: 1)
        }
    }
}

private final class OtherModuleNode: VapourSynthFilterNode {
    let script: VapourSynthScript
    let descriptor = NodeDescriptor(id: "other.script", placement: .frame)

    init(script: VapourSynthScript) {
        self.script = script
    }

    func setQuality(_ level: Int) {}
}

private final class Flag: Sendable {
    let value = Atomic(false)
}
