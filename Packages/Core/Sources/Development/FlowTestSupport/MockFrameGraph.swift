public import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI
public import Foundation
public import Synchronization

/// Frames from a list, as the root `FrameSource` the core makes of a decoder's output.
public final class MockRootSource: FrameSource {
    /// 64×36 NV12 at 30 fps, as `MockVideoDecoderFactory` outputs.
    public static let defaultSpec = StreamSpec(
        size: PixelSize(width: 64, height: 36), pixelFormat: .nv12, color: .bt709, geometry: .identity, frameRate: FrameRate(30)
    )

    public let spec: StreamSpec
    public let frames: [VideoFrame]
    /// `next()` calls, ends included.
    public let pulls = Atomic<Int>(0)
    public let resets = Atomic<Int>(0)
    /// Index of the next frame.
    private let position = Mutex(0)

    public init(spec: StreamSpec, frames: [VideoFrame]) {
        self.spec = spec
        self.frames = frames
    }

    /// `count` frames at `spec.frameRate` (30 fps without one) from PTS 0, sharing one IOSurface-backed buffer.
    public convenience init(spec: StreamSpec = defaultSpec, count: Int, generation: UInt32 = 0) throws {
        let buffer = try makeMockPixelBuffer(spec.pixelFormat, size: spec.size, range: spec.color.range)
        let duration = (spec.frameRate ?? FrameRate(30)).frameDuration
        let frames = (0..<count).map { index in
            VideoFrame(
                pixelBuffer: buffer, pts: duration * Int64(index), duration: duration, color: spec.color, geometry: spec.geometry,
                generation: generation
            )
        }
        self.init(spec: spec, frames: frames)
    }

    public func next() async throws -> VideoFrame? {
        pulls.wrappingAdd(1, ordering: .relaxed)
        return position.withLock { position in
            guard position < frames.count else { return nil }
            defer { position += 1 }
            return frames[position]
        }
    }

    /// Starts over from the first frame.
    public func reset() {
        resets.wrappingAdd(1, ordering: .relaxed)
        position.withLock { $0 = 0 }
    }
}

/// A Frame Graph node of `runtime` that keeps the arguments it was made with.
public final class MockFilterNode: FilterNode {
    public let descriptor: NodeDescriptor
    public let runtime: RuntimeID
    public let arguments: [String: PropertyValue]

    public init(_ id: String, runtime: RuntimeID = RuntimeID("mock-frame"), arguments: [String: PropertyValue] = [:]) {
        descriptor = NodeDescriptor(id: id, placement: .frame)
        self.runtime = runtime
        self.arguments = arguments
    }

    public func setQuality(_ level: Int) {}
}

/// A node type whose entries make one `MockFilterNode` each, of the type's id and runtime.
public struct MockNodeType: NodeType {
    public let id: String
    public let title: LocalizedStringResource
    public let runtime: RuntimeID
    public let graph: NodeGraph
    public let parameters: [NodeParameter]
    public let failsToMake: Bool
    /// What `files(for:)` returns, by parameter name.
    public let files: [String: [String]]
    public let isAddable: Bool

    public init(
        _ id: String,
        runtime: RuntimeID = RuntimeID("mock-frame"),
        graph: NodeGraph = .frame,
        parameters: [NodeParameter] = [],
        files: [String: [String]] = [:],
        failsToMake: Bool = false,
        isAddable: Bool = true
    ) {
        self.id = id
        title = LocalizedStringResource(stringLiteral: id)
        self.runtime = runtime
        self.graph = graph
        self.parameters = parameters
        self.files = files
        self.failsToMake = failsToMake
        self.isAddable = isAddable
    }

    public func files(for parameter: String) -> [String] {
        files[parameter] ?? []
    }

    public func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        if failsToMake { throw MockError(description: "\(id) cannot make nodes") }
        return [MockFilterNode(id, runtime: runtime, arguments: arguments)]
    }
}

/// `FrameRuntime` whose segments are `MockFrameSegment`s; ignores the nodes.
public final class MockFrameRuntime: FrameRuntime {
    /// Arguments of a `makeSegment` call.
    public struct Make: Sendable {
        public let nodes: [any RenderNode]
        public let input: any FrameSource
        public let maxHeldFrames: Int
        /// `nil` when the call threw.
        public let segment: MockFrameSegment?
    }

    public let id: RuntimeID
    /// What `requirements(for:)` returns.
    public let requirements: SegmentRequirements
    /// How its segments behave.
    public let segment: MockFrameSegment.Configuration
    public let failsToMake: Bool
    /// `makeSegment` waits for it, from call `ungatedMakes + 1` on.
    public let makeGate: MockGate?
    public let ungatedMakes: Int
    /// Nodes of each `requirements(for:)` call, in order.
    public let requirementQueries = Mutex<[[any RenderNode]]>([])
    /// Each `makeSegment` call, in order, failed ones included.
    public let makes = Mutex<[Make]>([])
    /// When each `makeSegment` call began, in order, including those still running.
    public let makeStarts = Mutex<[ContinuousClock.Instant]>([])

    public init(
        id: String = "mock-frame",
        requirements: SegmentRequirements = SegmentRequirements(pixelFormats: VideoPixelFormat.allCases, heldInputFrames: 0),
        segment: MockFrameSegment.Configuration = MockFrameSegment.Configuration(),
        failsToMake: Bool = false,
        makeGate: MockGate? = nil,
        ungatedMakes: Int = 0
    ) {
        self.id = RuntimeID(id)
        self.requirements = requirements
        self.segment = segment
        self.failsToMake = failsToMake
        self.makeGate = makeGate
        self.ungatedMakes = ungatedMakes
    }

    public func requirements(for nodes: [any RenderNode]) -> SegmentRequirements {
        requirementQueries.withLock { $0.append(nodes) }
        return requirements
    }

    public func makeSegment(_ nodes: [any RenderNode], input: any FrameSource, maxHeldFrames: Int) throws -> any FrameSource {
        makeStarts.withLock { $0.append(.now) }
        if makes.withLock({ $0.count }) >= ungatedMakes { makeGate?.pass() }
        var made: MockFrameSegment?
        defer { makes.withLock { $0.append(Make(nodes: nodes, input: input, maxHeldFrames: maxHeldFrames, segment: made)) } }
        if failsToMake { throw MockError(description: "\(id) cannot make a segment") }
        let segment = try MockFrameSegment(input: input, maxHeldFrames: maxHeldFrames, configuration: segment)
        made = segment
        return segment
    }
}

/// A segment that forwards its input's frames, optionally delayed, retimed, failing, or into buffers of its own.
public final class MockFrameSegment: FrameSource {
    public struct Configuration: Sendable {
        /// Before each output frame.
        public var delay: Delay?
        public var retiming: Retiming
        /// The `failsAtFrame`th `next()` since the segment was made or reset (1-based) throws instead of returning.
        public var failsAtFrame: Int?
        /// Outputs go into a pool of `maxHeldFrames` buffers of its own, as a GPU runtime's (contents not copied), and
        /// `next()` waits while downstream holds them all; otherwise outputs keep the input's buffers.
        public var ownsOutputs: Bool
        /// The layout of its outputs, which go into buffers of its own as with `ownsOutputs`; `nil` keeps the input's.
        public var outputFormat: VideoPixelFormat?

        public init(
            delay: Delay? = nil,
            retiming: Retiming = .none,
            failsAtFrame: Int? = nil,
            ownsOutputs: Bool = false,
            outputFormat: VideoPixelFormat? = nil
        ) {
            self.delay = delay
            self.retiming = retiming
            self.failsAtFrame = failsAtFrame
            self.ownsOutputs = ownsOutputs
            self.outputFormat = outputFormat
        }
    }

    public enum Delay: Sendable {
        case sleep(Duration)
        case gate(MockFrameGate)
    }

    public enum Retiming: Sendable {
        /// One output per input frame, unchanged.
        case none
        /// Resamples to `rate` from the first input PTS after a reset: each output shows the input frame whose interval
        /// covers its PTS, dropping or repeating frames; `spec.frameRate` becomes `rate`.
        case frameRate(FrameRate)
        /// The outputs of each input frame, in order; `spec` unchanged. May break PTS order, for `FlowGraph`'s checks.
        case custom(@Sendable (VideoFrame) -> [VideoFrame])
    }

    public let spec: StreamSpec
    public let input: any FrameSource
    public let maxHeldFrames: Int
    public let configuration: Configuration
    public let resets = Atomic<Int>(0)
    /// The landing of each reset, in order; `nil` for a plain `reset()`.
    public let landings = Mutex<[Int64?]>([])
    /// `next()` calls that waited for downstream to release an output (`ownsOutputs`).
    public let outputWaits = Atomic<Int>(0)
    /// Frames `next()` returned.
    public let outputs = Atomic<Int>(0)
    /// `next()` and `reset()` calls made while a `next()` ran, which the core never makes (`FrameSource`).
    public let overlaps = Atomic<Int>(0)
    /// `next()` calls running.
    private let running = Atomic<Int>(0)
    /// At most `maxHeldFrames` outputs alive at once.
    private let pool: PixelBufferPool?
    private let state = Mutex(State())

    private struct State {
        /// Bumped by `reset`, so a `next()` it overtook leaves the new state alone.
        var epoch = 0
        var pulls = 0
        /// `frameRate`: the input frame shown and the next output PTS.
        var current: VideoFrame?
        var nextPTS: MediaTime?
        /// `custom`: outputs not returned yet.
        var pending: [VideoFrame] = []
    }

    public init(input: any FrameSource, maxHeldFrames: Int, configuration: Configuration = Configuration()) throws {
        precondition(maxHeldFrames > 0, "a segment holds at least one output")
        self.input = input
        self.maxHeldFrames = maxHeldFrames
        self.configuration = configuration
        var spec = input.spec
        if case .frameRate(let rate) = configuration.retiming { spec.frameRate = rate }
        if let format = configuration.outputFormat { spec.pixelFormat = format }
        self.spec = spec
        let ownsOutputs = configuration.ownsOutputs || configuration.outputFormat != nil
        pool = ownsOutputs ? try PixelBufferPool(spec, allocationThreshold: maxHeldFrames) : nil
    }

    /// A `next()` that a `reset` overtakes returns `nil`.
    public func next() async throws -> VideoFrame? {
        if running.wrappingAdd(1, ordering: .relaxed).oldValue > 0 { overlaps.wrappingAdd(1, ordering: .relaxed) }
        defer { running.wrappingSubtract(1, ordering: .relaxed) }
        let (epoch, pull) = state.withLock { state in
            state.pulls += 1
            return (state.epoch, state.pulls)
        }
        switch configuration.delay {
        case nil: break
        case .sleep(let duration): try await Task.sleep(for: duration)
        case .gate(let gate): try await gate.pass()
        }
        if pull == configuration.failsAtFrame { throw MockError(description: "segment failed at frame \(pull)") }
        let frame: VideoFrame? = switch configuration.retiming {
        case .none: try await input.next()
        case .frameRate(let rate): try await resample(to: rate, epoch: epoch)
        case .custom(let transform): try await map(transform, epoch: epoch)
        }
        guard let frame, state.withLock({ $0.epoch }) == epoch else { return nil }
        guard let pool else { return counted(frame) }
        let output = try await output(frame, into: pool)
        return state.withLock { $0.epoch } == epoch ? counted(output) : nil
    }

    private func counted(_ frame: VideoFrame) -> VideoFrame {
        outputs.wrappingAdd(1, ordering: .relaxed)
        return frame
    }

    /// Drops the retiming state; does not reset the input, which `FlowGraph` resets itself.
    public func reset() {
        reset(landing: nil)
    }

    /// `reset()`, which keeps `landing` in `landings`; every frame still gets its picture.
    public func reset(landing: Int64?) {
        landings.withLock { $0.append(landing) }
        if running.load(ordering: .relaxed) > 0 { overlaps.wrappingAdd(1, ordering: .relaxed) }
        resets.wrappingAdd(1, ordering: .relaxed)
        state.withLock { state in state = State(epoch: state.epoch + 1) }
    }

    private func resample(to rate: FrameRate, epoch: Int) async throws -> VideoFrame? {
        var (current, pts) = state.withLock { ($0.current, $0.nextPTS) }
        if current == nil {
            current = try await input.next()
            pts = current?.pts
        }
        guard var shown = current, let pts else { return nil }
        while shown.pts + shown.duration <= pts {
            guard let frame = try await input.next() else { return nil }
            shown = frame
        }
        let duration = rate.frameDuration
        let kept = state.withLock { state in
            guard state.epoch == epoch else { return false }
            state.current = shown
            state.nextPTS = pts + duration
            return true
        }
        guard kept else { return nil }
        return VideoFrame(
            pixelBuffer: shown.pixelBuffer, pts: pts, duration: duration, color: shown.color, geometry: shown.geometry,
            generation: shown.generation, fields: shown.fields
        )
    }

    private func map(_ transform: @Sendable (VideoFrame) -> [VideoFrame], epoch: Int) async throws -> VideoFrame? {
        while true {
            let (stale, pending) = state.withLock { state -> (Bool, VideoFrame?) in
                guard state.epoch == epoch else { return (true, nil) }
                return (false, state.pending.isEmpty ? nil : state.pending.removeFirst())
            }
            if stale { return nil }
            if let pending { return pending }
            guard let frame = try await input.next() else { return nil }
            let outputs = transform(frame)
            state.withLock { state in
                if state.epoch == epoch { state.pending += outputs }
            }
        }
    }

    private func output(_ frame: VideoFrame, into pool: PixelBufferPool) async throws -> VideoFrame {
        var waited = false
        while true {
            switch pool.makeBuffer() {
            case .buffer(let buffer):
                return VideoFrame(
                    pixelBuffer: buffer, pts: frame.pts, duration: frame.duration, color: frame.color, geometry: frame.geometry,
                    generation: frame.generation, fields: frame.fields
                )
            case .exhausted:
                if !waited {
                    waited = true
                    outputWaits.wrappingAdd(1, ordering: .relaxed)
                }
                try await Task.sleep(for: .milliseconds(1))
            case .failed(let status):
                throw MockError(description: "pixel buffer: \(status)")
            }
        }
    }
}

/// Holds each `pass()` until the test lets it through, without blocking a thread; a cancelled task's `pass()` throws
/// `CancellationError`.
public final class MockFrameGate: Sendable {
    private struct State {
        var opened = false
        var permits = 0
        var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    /// Calls of `pass()` so far, including those waiting.
    public let arrivals = Atomic<Int>(0)
    private let state = Mutex(State())
    private let ids = Atomic<Int>(0)

    public init() {}

    /// Lets `count` waiting or later callers through.
    public func release(_ count: Int = 1) {
        let resumed = state.withLock { state in
            state.permits += count
            let resumed = min(state.permits, state.waiters.count)
            state.permits -= resumed
            defer { state.waiters.removeFirst(resumed) }
            return state.waiters.prefix(resumed).map(\.continuation)
        }
        for continuation in resumed {
            continuation.resume()
        }
    }

    /// Lets waiting and later callers through.
    public func open() {
        let waiters = state.withLock { state in
            state.opened = true
            defer { state.waiters = [] }
            return state.waiters.map(\.continuation)
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func pass() async throws {
        arrivals.wrappingAdd(1, ordering: .relaxed)
        let id = ids.wrappingAdd(1, ordering: .relaxed).newValue
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.opened { return .success(()) }
                    if state.permits > 0 {
                        state.permits -= 1
                        return .success(())
                    }
                    state.waiters.append((id, continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
