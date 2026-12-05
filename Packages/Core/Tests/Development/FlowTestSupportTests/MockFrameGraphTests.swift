import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// `MockFrameRuntime`, `MockFrameSegment`, `MockRootSource`, and `MockNodeType` behave as the Frame Graph tests rely on.
struct MockFrameGraphTests {
    /// Every frame `source` returns until it ends.
    func drain(_ source: any FrameSource) async throws -> [VideoFrame] {
        var frames: [VideoFrame] = []
        while let frame = try await source.next() {
            frames.append(frame)
        }
        return frames
    }

    func segment(
        _ configuration: MockFrameSegment.Configuration = MockFrameSegment.Configuration(),
        frames: Int = 30,
        maxHeldFrames: Int = 4
    ) throws -> (MockRootSource, MockFrameSegment) {
        let root = try MockRootSource(count: frames)
        return try (root, MockFrameSegment(input: root, maxHeldFrames: maxHeldFrames, configuration: configuration))
    }

    @Test func rootReturnsItsFramesThenEndsAndStartsOverOnReset() async throws {
        let root = try MockRootSource(count: 3)
        #expect(try await drain(root).map(\.pts) == root.frames.map(\.pts))
        #expect(try await root.next() == nil)
        root.reset()
        #expect(try await root.next()?.pts == .zero)
        #expect(root.resets.load(ordering: .relaxed) == 1)
    }

    @Test func passthroughForwardsTheInputUnchanged() async throws {
        let (root, segment) = try segment()
        let frames = try await drain(segment)
        #expect(segment.spec == root.spec)
        #expect(frames.map(\.pts) == root.frames.map(\.pts))
        #expect(frames.allSatisfy { $0.pixelBuffer === root.frames[0].pixelBuffer }, "Passthrough keeps the input's buffers")
    }

    /// 30 fps resampled to 24 fps drops frames and to 60 fps repeats them; either way PTS increase by the output frame
    /// duration and stay within the input's time, as `FlowGraph` checks.
    @Test(arguments: [(FrameRate(24), 24), (FrameRate(60), 60)])
    func frameRateRetimingKeepsPTSMonotonicWithinTheInput(rate: FrameRate, count: Int) async throws {
        let (root, segment) = try segment(MockFrameSegment.Configuration(retiming: .frameRate(rate)))
        let frames = try await drain(segment)
        #expect(segment.spec.frameRate == rate)
        #expect(frames.count == count, "One second of input")
        #expect(frames.allSatisfy { $0.duration == rate.frameDuration })
        for (index, frame) in frames.enumerated() {
            #expect(frame.pts == rate.frameDuration * Int64(index))
        }
        let inputEnd = try #require(root.frames.last.map { $0.pts + $0.duration })
        #expect(try #require(frames.last).pts < inputEnd)
    }

    @Test func customRetimingReturnsEachInputsOutputsInOrder() async throws {
        let (root, segment) = try segment(MockFrameSegment.Configuration(retiming: .custom { frame in
            [frame, frame]
        }), frames: 3)
        #expect(try await drain(segment).map(\.pts) == root.frames.flatMap { [$0.pts, $0.pts] })
    }

    /// After both reset, as `FlowGraph` resets from the root down, the segment resamples from the first input again.
    @Test func resetDropsTheRetimingState() async throws {
        let (root, segment) = try segment(MockFrameSegment.Configuration(retiming: .frameRate(FrameRate(60))))
        for _ in 0..<5 {
            _ = try await segment.next()
        }
        root.reset()
        segment.reset()
        #expect(try await segment.next()?.pts == .zero)
        #expect(segment.resets.load(ordering: .relaxed) == 1)
        #expect(root.resets.load(ordering: .relaxed) == 1, "The segment leaves its input to FlowGraph")
    }

    @Test func throwsAtTheConfiguredFrameAfterEachReset() async throws {
        let (_, segment) = try segment(MockFrameSegment.Configuration(failsAtFrame: 2))
        _ = try await segment.next()
        await #expect(throws: MockError.self) { try await segment.next() }
        #expect(try await segment.next() != nil, "Only that frame fails")
        segment.reset()
        _ = try await segment.next()
        await #expect(throws: MockError.self) { try await segment.next() }
    }

    @Test(.timeLimit(.minutes(1)))
    func gateHoldsEachFrameUntilReleased() async throws {
        let gate = MockFrameGate()
        let (root, segment) = try segment(MockFrameSegment.Configuration(delay: .gate(gate)))
        let pull = Task { try await segment.next() }
        while gate.arrivals.load(ordering: .relaxed) == 0 {
            await Task.yield()
        }
        #expect(root.pulls.load(ordering: .relaxed) == 0, "Held before pulling its input")
        gate.release()
        #expect(try await pull.value?.pts == .zero)
        gate.release()
        #expect(try await segment.next()?.pts == root.frames[1].pts, "A release before the pull lets it through")
    }

    @Test(.timeLimit(.minutes(1)))
    func resetOvertakingAHeldPullEndsIt() async throws {
        let gate = MockFrameGate()
        let (root, segment) = try segment(MockFrameSegment.Configuration(delay: .gate(gate)))
        let pull = Task { try await segment.next() }
        while gate.arrivals.load(ordering: .relaxed) == 0 {
            await Task.yield()
        }
        segment.reset()
        gate.release()
        #expect(try await pull.value == nil)
        gate.open()
        #expect(try await segment.next()?.pts == root.frames[1].pts, "The overtaken pull dropped its frame")
        #expect(segment.overlaps.load(ordering: .relaxed) == 1, "A reset the core never makes is counted")
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAHeldPullThrows() async throws {
        let gate = MockFrameGate()
        let (_, segment) = try segment(MockFrameSegment.Configuration(delay: .gate(gate)))
        let pull = Task { try await segment.next() }
        while gate.arrivals.load(ordering: .relaxed) == 0 {
            await Task.yield()
        }
        pull.cancel()
        await #expect(throws: CancellationError.self) { try await pull.value }
    }

    @Test func sleepDelaysEachFrame() async throws {
        let (_, segment) = try segment(MockFrameSegment.Configuration(delay: .sleep(.milliseconds(20))))
        let clock = ContinuousClock()
        let start = clock.now
        _ = try await segment.next()
        _ = try await segment.next()
        #expect(clock.now - start >= .milliseconds(40))
    }

    /// With buffers of its own, the segment waits while downstream holds `maxHeldFrames` outputs.
    @Test(.timeLimit(.minutes(1)))
    func ownOutputsHonourMaxHeldFrames() async throws {
        let (root, segment) = try segment(MockFrameSegment.Configuration(ownsOutputs: true), maxHeldFrames: 2)
        var held = try await [#require(segment.next()), #require(segment.next())]
        #expect(held.allSatisfy { $0.pixelBuffer !== root.frames[0].pixelBuffer })
        let pull = Task { try await segment.next()?.pts }
        while segment.outputWaits.load(ordering: .relaxed) == 0 {
            await Task.yield()
        }
        held.removeFirst()
        #expect(try await pull.value == root.frames[2].pts)
        #expect(held.count == 1)
    }

    @Test func runtimeRecordsItsCallsAndFailsToMakeWhenConfigured() throws {
        let requirements = SegmentRequirements(pixelFormats: [.p010], heldInputFrames: 2)
        let runtime = MockFrameRuntime(requirements: requirements)
        let node = MockShaderNode("node")
        #expect(runtime.requirements(for: [node]) == requirements)
        let root = try MockRootSource(count: 1)
        let segment = try runtime.makeSegment([node], input: root, maxHeldFrames: 3)
        #expect(segment.spec == root.spec)

        let failing = MockFrameRuntime(failsToMake: true)
        #expect(throws: MockError.self) { try failing.makeSegment([node], input: root, maxHeldFrames: 3) }

        #expect(runtime.requirementQueries.withLock { $0.map { $0.map(\.descriptor.id) } } == [["node"]])
        let made = runtime.makes.withLock { $0.map { ($0.maxHeldFrames, $0.segment === segment, $0.input === root) } }
        #expect(made.count == 1 && made[0] == (3, true, true))
        #expect(failing.makes.withLock { $0.map { $0.segment == nil } } == [true])
    }

    @Test func nodeTypeMakesAFilterNodeWithItsArguments() throws {
        let nodes = try MockNodeType("blur").make(["radius": .int(3)])
        let node = try #require(nodes.first as? MockFilterNode)
        #expect(nodes.count == 1)
        #expect(node.descriptor.placement == .frame && node.descriptor.id == "blur")
        #expect(node.runtime == RuntimeID("mock-frame") && node.arguments == ["radius": .int(3)])
        #expect(throws: MockError.self) { try MockNodeType("blur", failsToMake: true).make([:]) }
    }
}
