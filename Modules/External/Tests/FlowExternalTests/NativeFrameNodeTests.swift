@testable import FlowExternal
@_spi(Benchmark) @testable import FlowMetal
@testable import FlowModuleConformance
import AllocationCounter
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Metal
import Synchronization
import Testing

/// A change a node's `prepare` makes to its output.
private typealias SpecChange = @Sendable (inout FlowStreamSpec) -> Void

/// What a Frame Graph type made in Swift and its nodes saw, its `ctx`.
private final class FrameRecord: Sendable {
    /// `node` for each node `destroy` (with whether on the main thread), `type` for the type's, in order.
    let destroys = Mutex<[String]>([])
    /// The input and the output as Flow filled it, of the last `prepare`.
    let prepared = Mutex<(input: FlowStreamSpec, output: FlowStreamSpec)?>(nil)
    /// What `prepare` writes into the output.
    let change = Mutex<SpecChange> { $0.width /= 2 }
    /// The plane counts of the last `encode`, and whether every texture was there.
    let encoded = Mutex<Encoded?>(nil)

    struct Encoded {
        var input: UInt32
        var output: UInt32
        var complete: Bool
        var position: Double
        /// The first index of the window's frames, how many there are, and whether each has every plane and an index one
        /// above that of the frame before.
        var firstIndex: UInt64
        var window: UInt32
        var windowComplete: Bool
        /// The place in the window of the frame whose planes are `input`.
        var current: Int?
    }

    /// Retained, never released: the registrar may destroy the type after the test let go of this.
    var ctx: UnsafeMutableRawPointer { Unmanaged.passRetained(self).toOpaque() }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> FrameRecord {
        // swiftlint:disable:next force_unwrapping - These tests set ctx.
        Unmanaged<FrameRecord>.fromOpaque(ctx!).takeUnretainedValue()
    }
}

private func persistentStr(_ text: String) -> FlowStr {
    FlowStr(data: strdup(text), length: UInt64(text.utf8.count))
}

/// The layouts of the node's `pixel_formats`: an unknown one, then NV12 and P010.
private nonisolated(unsafe) let pixelFormats: UnsafePointer<UInt32> = {
    let formats = UnsafeMutablePointer<UInt32>.allocate(capacity: 3)
    formats.initialize(from: [0x5858_5858, FLOW_PIXEL_FORMAT_NV12, FLOW_PIXEL_FORMAT_P010], count: 3)
    return UnsafePointer(formats)
}()

/// A Frame Graph node: `prepare` applies the record's `change` (by default halves the width); `encode` records the pass.
private nonisolated(unsafe) let filterNode: FlowFrameNode = {
    var filter = FlowMetal4FilterNode.empty()
    filter.pixel_formats = pixelFormats
    filter.pixel_format_count = 3
    filter.prepare = { ctx, input, _, output, _ in
        guard let input, let output else { return FLOW_ERROR_FAILED }
        let record = FrameRecord.from(ctx)
        record.prepared.withLock { $0 = (input.pointee, output.pointee) }
        record.change.withLock { $0 }(&output.pointee)
        return FLOW_OK
    }
    filter.encode = { ctx, _, pass in
        guard let pass = pass?.pointee else { return }
        let input = UnsafeBufferPointer(start: pass.input, count: Int(pass.input_count))
        let output = UnsafeBufferPointer(start: pass.output, count: Int(pass.output_count))
        var encoded = FrameRecord.Encoded(
            input: pass.input_count, output: pass.output_count, complete: input.allSatisfy { $0 != nil } && output.allSatisfy { $0 != nil },
            position: pass.position, firstIndex: 0, window: pass.window_count, windowComplete: true
        )
        // Not `for … in 0..<n`: unoptimized, its iterator allocates.
        var place = 0
        while place < Int(pass.window_count) {
            guard let frame = pass.window?[place]?.pointee else { return }
            let planes = UnsafeBufferPointer(start: frame.planes, count: Int(frame.plane_count))
            if place == 0 { encoded.firstIndex = frame.index }
            encoded.windowComplete = encoded.windowComplete && frame.size == UInt32(MemoryLayout<FlowMetal4WindowFrame>.stride)
                && frame.index == encoded.firstIndex + UInt64(place) && planes.count == input.count && planes.allSatisfy { $0 != nil }
            if frame.planes == pass.input { encoded.current = place }
            place += 1
        }
        FrameRecord.from(ctx).encoded.withLock { $0 = encoded }
    }
    let interface = UnsafeMutablePointer<FlowMetal4FilterNode>.allocate(capacity: 1)
    interface.initialize(to: filter)
    var node = FlowFrameNode.empty()
    node.runtime = persistentStr(FLOW_RUNTIME_METAL4)
    node.runtime_interface = UnsafeRawPointer(interface)
    node.destroy = { ctx in
        FrameRecord.from(ctx).destroys.withLock { $0.append(pthread_main_np() != 0 ? "node" : "node off main") }
    }
    return node
}()

/// `filterNode` with the arguments `before`, `after`, and `passes` as its window and `passes_input_frames`; with `revision1`,
/// of the size before those fields, which are set all the same: what follows a module's smaller struct in memory.
private func addFilterNode(
    _ ctx: UnsafeMutableRawPointer?,
    _ arguments: [String: Any],
    add: (UnsafePointer<FlowFrameNode>) -> Int32
) -> Int32 {
    var filter = filterNode.runtime_interface.load(as: FlowMetal4FilterNode.self)
    filter.frames_before = UInt32(arguments["before"] as? Int ?? 0)
    filter.frames_after = UInt32(arguments["after"] as? Int ?? 0)
    filter.passes_input_frames = arguments["passes"] as? Bool == true ? 1 : 0
    if arguments["revision1"] as? Bool == true { filter.size = 48 }
    var node = filterNode
    node.ctx = ctx
    return withUnsafePointer(to: filter) { filter in
        node.runtime_interface = UnsafeRawPointer(filter)
        return add(&node)
    }
}

/// A type whose `make` adds `filterNode`, or with the argument `display` a Display Graph node, under the argument `id`.
private func frameType(ctx: UnsafeMutableRawPointer, graph: Int32) -> FlowNodeType {
    var type = FlowNodeType.empty()
    type.ctx = ctx
    type.title = persistentStr("Frames")
    type.graph = graph
    type.make = { ctx, arguments, sink, error in
        guard let sink, let object = try? JSONSerialization.jsonObject(with: Data(arguments.string.utf8)) as? [String: Any] else {
            return FLOW_ERROR_FAILED
        }
        let id = object["id"] as? String ?? "com.example.synthetic.frames"
        return withFlowStr(id) { id in
            if object["display"] as? Bool == true {
                var node = FlowDisplayNode.empty()
                node.ctx = ctx
                return sink.pointee.add_display_node(sink.pointee.ctx, id, &node, error)
            }
            return addFilterNode(ctx, object) { sink.pointee.add_frame_node(sink.pointee.ctx, id, $0, error) }
        }
    }
    type.destroy = { ctx in FrameRecord.from(ctx).destroys.withLock { $0.append("type") } }
    return type
}

/// `register_node_type` of Frame Graph types and `FlowNodeSink.add_frame_node`, for types made in Swift; Flow's segment
/// runs the module's nodes in `FrameSegmentRunner`, and the conformance scenario `frame-node` on the GPU.
@MainActor
struct NativeFrameNodeTests {
    let registrar = RecordingComponentRegistrar()
    private let record = FrameRecord()

    private func register(graph: Int32 = FLOW_NODE_GRAPH_FRAME, capabilities: Set<String> = NativeHost.capabilities) -> (code: Int32, message: String) {
        let registry = NativeRegistry(
            moduleID: "com.example.synthetic", capabilities: capabilities, uses: NativeHost.capabilities,
            lifetime: .passRetained(ModuleLifetime()), releases: MainThreadRelease()
        )
        registry.registry = registrar
        var type = frameType(ctx: record.ctx, graph: graph)
        var info = FlowComponentInfo.empty()
        return withFlowStr("com.example.synthetic.frames") { id in
            info.id = id
            return withModuleError { registry.vtable.pointee.register_node_type(registry.vtable.pointee.ctx, &info, &type, $0) }
        }
    }

    private func registeredType() throws -> NativeNodeType {
        try #require(registrar.nodeTypes.first as? NativeNodeType)
    }

    private func node(_ arguments: [String: PropertyValue] = [:]) throws -> NativeMetal4FilterNode {
        try #require(registeredType().make(arguments).first as? NativeMetal4FilterNode)
    }

    @Test func registersAFrameType() throws {
        #expect(register().code == FLOW_OK)
        let type = try registeredType()
        #expect(type.graph == .frame && type.runtime == RuntimeID(FLOW_RUNTIME_METAL4))
    }

    /// The module keeps a type Flow refused.
    @Test func frameTypesNeedFrameNode() {
        let result = register(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_FRAME_NODE]))
        #expect(result.code == FLOW_ERROR_INCOMPATIBLE && result.message == "Flow lacks frame.node")
        #expect(registrar.nodeTypes.isEmpty)
        #expect(record.destroys.withLock { $0 }.isEmpty)
    }

    @Test func frameNodesNeedTheirRuntimesCapability() {
        _ = register(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_FRAME_NODE_METAL4]))
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks frame.node.metal4")) {
            try registeredType().make([:])
        }
    }

    /// Only a node that reads neighbors or passes frames on: Flow would run it without them.
    @Test(arguments: [["before": .int(1)], ["after": .int(1)], ["passes": .bool(true)]] as [[String: PropertyValue]])
    func windowsNeedTheirCapability(arguments: [String: PropertyValue]) throws {
        _ = register(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_FRAME_NODE_WINDOW]))
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks frame.node.window")) {
            try registeredType().make(arguments)
        }
        #expect(try node().window == .single)
    }

    @Test(arguments: [["before": .int(5)], ["after": .int(5)], ["after": .int(Int(UInt32.max))]] as [[String: PropertyValue]])
    func refusesAWindowAboveTheMaximum(arguments: [String: PropertyValue]) {
        _ = register()
        let message = "com.example.synthetic.frames reads more than 4 frames before or after"
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: message)) { try registeredType().make(arguments) }
    }

    @Test func readsTheWindow() throws {
        _ = register()
        let node = try node(["before": .int(4), "after": .int(2), "passes": .bool(true)])
        #expect(node.window == FrameWindow(before: 4, after: 2) && node.passesInputFrames)
        let single = try self.node()
        #expect(single.window == .single && !single.passesInputFrames)
    }

    /// A module built before `frame.node.window` reads one frame, whatever follows its smaller struct.
    @Test func readsNoWindowOfTheFirstRevision() throws {
        #expect(MemoryLayout<FlowMetal4FilterNode>.offset(of: \.frames_before) == 48)
        _ = register(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_FRAME_NODE_WINDOW]))
        let node = try node(["before": .int(1), "after": .int(1), "passes": .bool(true), "revision1": .bool(true)])
        #expect(node.window == .single && !node.passesInputFrames)
    }

    /// Each type adds only nodes of its graph.
    @Test func sinkRefusesNodesOfTheOtherGraph() {
        _ = register()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "a Display Graph node for a node type of the Frame Graph")) {
            try registeredType().make(["display": .bool(true)])
        }
        registrar.nodeTypes.forEach { registrar.unregister($0) }
        _ = register(graph: FLOW_NODE_GRAPH_DISPLAY)
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "a Frame Graph node for a node type of the Display Graph")) {
            try registeredType().make([:])
        }
    }

    @Test func sinkRefusesIDsOutsideTheModule() {
        _ = register()
        let message = #"component id "com.example.other.a" must start with "com.example.synthetic." (the manifest's id and a dot)"#
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: message)) {
            try registeredType().make(["id": .string("com.example.other.a")])
        }
    }

    /// Layouts Flow does not know are left out.
    @Test func wrapsAFrameNode() throws {
        _ = register()
        let node = try node()
        #expect(node.descriptor == NodeDescriptor(id: "com.example.synthetic.frames", placement: .frame))
        #expect(node.runtime == RuntimeID(FLOW_RUNTIME_METAL4))
        #expect(node.pixelFormats == [.nv12, .p010])
    }

    /// Flow fills `output` with the input, so a node that writes only the width keeps the rest.
    @Test func prepareStartsTheOutputAsTheInput() throws {
        _ = register()
        let device = try #require(MTLCreateSystemDefaultDevice())
        let input = StreamSpec(
            size: PixelSize(width: 64, height: 32), pixelFormat: .p010,
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft),
            hdr: HDRMetadata(maxCLL: 1000), geometry: FrameGeometry(rotation: .clockwise90), frameRate: FrameRate(24_000, 1001),
            timeGrid: FrameRate(60_000, 1001)
        )
        var expected = input
        expected.size.width = 32
        #expect(try node().prepare(input: input, device: device) == expected)
        let prepared = try #require(record.prepared.withLock { $0 })
        #expect(prepared.output.size == UInt32(MemoryLayout<FlowStreamSpec>.stride))
        #expect(prepared.output.width == 64 && prepared.output.pixel_format == FLOW_PIXEL_FORMAT_P010)
        #expect(prepared.output.frame_rate_numerator == 24_000 && prepared.output.frame_rate_denominator == 1001)
        #expect(prepared.output.color_transfer == 16 && prepared.input.color_transfer == 16)
    }

    /// What the module changes in the output, and the spec Flow takes or why it refuses it.
    enum OutputChange: CaseIterable, Sendable {
        case transfer, layout, unknownLayout, noWidth

        static let input = StreamSpec(
            size: PixelSize(width: 64, height: 32), pixelFormat: .nv12,
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft),
            geometry: .identity, frameRate: FrameRate(24)
        )

        fileprivate var apply: SpecChange {
            switch self {
            case .transfer: { $0.color_transfer = UInt8(TransferCharacteristics.bt709.h273) }
            case .layout: { $0.pixel_format = FLOW_PIXEL_FORMAT_P010 }
            case .unknownLayout: { $0.pixel_format = 0x5858_5858 }
            case .noWidth: { $0.width = 0 }
            }
        }

        var expected: Result<StreamSpec, NativeModuleError> {
            var spec = Self.input
            switch self {
            case .transfer:
                spec.color.transfer = .bt709
                return .success(spec)
            case .layout:
                spec.pixelFormat = .p010
                return .success(spec)
            case .unknownLayout:
                return .failure(.invalid("output pixel format \(0x5858_5858) is unknown"))
            case .noWidth:
                return .failure(.invalid("output size 0×32"))
            }
        }
    }

    /// A changed color is read from its codes, a changed layout taken, and an unknown layout or an empty size refused.
    @Test(arguments: OutputChange.allCases) func prepareTakesTheModulesOutput(_ change: OutputChange) throws {
        _ = register()
        record.change.withLock { $0 = change.apply }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let node = try node()
        switch change.expected {
        case .success(let expected):
            #expect(try node.prepare(input: OutputChange.input, device: device) == expected)
        case .failure(let error):
            #expect(throws: error) { try node.prepare(input: OutputChange.input, device: device) }
        }
    }

    /// The adapter's `encode` allocates nothing per frame (docs/benchmark.md#abstraction-tax): the pass, the frames of its
    /// window, and their planes are on the stack, also for the largest window.
    @Test(.requiresMetal4, arguments: [(0, 0), (1, 2), (4, 4)]) func encodeAllocatesNothing(before: Int, after: Int) throws {
        _ = register()
        let runner = try NodePassRunner()
        let planes = try [runner.texture(width: 4, height: 4), runner.texture(width: 2, height: 2)]
        let picture = Metal4FramePlanes(planes: SourceTextures(planes, format: .nv12))
        let frames = (0..<before + 1 + after).map { Metal4WindowFrame(planes: picture, index: 7 + UInt64($0)) }
        let pass = Metal4FramePass(frames: frames, current: before, output: picture, position: 0.25)
        let node = try node(["before": .int(before), "after": .int(after)])
        let encoder = try runner.begin(textures: planes)
        // Warm up: lazily made statics.
        node.encode(encoder, pass: pass)
        let started = flow_test_allocations_start() == 0
        // Not `for … in 0..<n`: unoptimized, its iterator allocates.
        var round = 0
        while round < 200 {
            round += 1
            node.encode(encoder, pass: pass)
        }
        let allocations = flow_test_allocations_stop()
        try runner.end(encoder, commits: false)
        try #require(started, "another malloc logger is installed")
        #expect(allocations == 0)
        let encoded = try #require(record.encoded.withLock { $0 })
        #expect(encoded.input == 2 && encoded.output == 2 && encoded.complete)
        #expect(encoded.position == 0.25 && encoded.firstIndex == 7)
        #expect(Int(encoded.window) == frames.count && encoded.windowComplete && encoded.current == before)
    }

    /// Flow's segment passes every plane of the input and output, and the node's `destroy` runs on the main thread once
    /// the segment is gone.
    @Test(.requiresMetal4) func segmentEncodesEveryPlane() async throws {
        _ = register()
        let type = try registeredType()
        _ = try await FrameSegmentRunner.run(Task.detached { try type.make([:]) }.value, inputs: [[0.5, 0.5, 0.5]])
        #expect(record.encoded.withLock { $0 }.map { [$0.input, $0.output] } == [2, 2])
        #expect(record.encoded.withLock { $0?.complete } == true)
        let deadline = ContinuousClock.now + .seconds(2)
        while record.destroys.withLock(\.isEmpty), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(record.destroys.withLock { $0 } == ["node"])
    }
}
