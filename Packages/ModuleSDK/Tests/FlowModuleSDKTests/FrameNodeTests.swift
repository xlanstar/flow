import CoreVideo
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Synchronization
import Testing

/// A Frame Graph type whose entries make what `nodes` returns.
private struct FrameType: NodeType {
    let id = "com.example.sample.frames"
    let title = "Frames"
    var graph = NodeGraph.frame
    let parameters: [NodeParameter] = []
    let nodes: @Sendable () -> [any RenderNode]

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        nodes()
    }
}

/// Halves the width, or with `changesRate` the frame rate too.
private final class Halving: Metal4FilterNode {
    let id = "com.example.sample.halving"
    let pixelFormats: [VideoPixelFormat] = [.nv12]
    let changesRate: Bool

    init(changesRate: Bool = false) {
        self.changesRate = changesRate
    }

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        var output = input
        output.size.width /= 2
        if changesRate { output.frameRate = Rational(50, 1) }
        return output
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {}
}

/// Reads `window` and outputs at `rate`; records the indices each `encode` got, in new arrays if `allocates`. It calls no
/// Metal, so its allocations hold under Metal's debug layer, which scripts/test.sh turns on.
private final class Windowed: Metal4FilterNode {
    let id = "com.example.sample.windowed"
    let pixelFormats: [VideoPixelFormat] = [.nv12]
    let window: FrameWindow
    let passesInputFrames: Bool
    let rate: Rational?
    let allocates: Bool
    private let records: Mutex<(indices: [UInt64], positions: [Double])>

    /// Of each `encode`, the indices of its frames.
    var indices: [[UInt64]] {
        let all = records.withLock(\.indices)
        let count = window.before + 1 + window.after
        return stride(from: 0, to: all.count, by: count).map { Array(all[$0..<$0 + count]) }
    }

    var positions: [Double] { records.withLock(\.positions) }

    init(_ window: FrameWindow = .single, passesInputFrames: Bool = false, rate: Rational? = nil, allocates: Bool = false) {
        self.window = window
        self.passesInputFrames = passesInputFrames
        self.rate = rate
        self.allocates = allocates
        var records: (indices: [UInt64], positions: [Double]) = ([], [])
        records.indices.reserveCapacity(1000)
        records.positions.reserveCapacity(1000)
        self.records = Mutex(records)
    }

    func prepare(input: StreamSpec, device: any MTLDevice) throws -> StreamSpec {
        var output = input
        output.frameRate = rate ?? input.frameRate
        return output
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4FramePass) {
        records.withLock { records in
            // Not `for`: iterating a range allocates in debug builds.
            var offset = -window.before
            while offset <= window.after {
                records.indices.append(pass.frame(offset).index)
                offset += 1
            }
            records.positions.append(pass.position)
            if allocates { records.positions = records.positions.map { $0 + 0 } }
        }
    }
}

/// Lists every capability but `.frameNodeWindow` in its `uses`.
private final class WindowlessModule: FlowModule {
    static let uses = Capability.all.subtracting([.frameNodeWindow])

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        try components.register(FrameType { [Windowed(FrameWindow(after: 1))] })
    }
}

/// A Frame Graph node of no runtime.
private final class PlainFilter: FilterNode {
    let id = "com.example.sample.plain"
}

/// Shared IOSurface-backed NV12 of `y`, `cb`, and `cr` in every sample.
private func nv12(width: Int, height: Int, y: UInt8, cb: UInt8, cr: UInt8) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    CVPixelBufferCreate(nil, width, height, VideoPixelFormat.nv12.rawValue, attributes, &made)
    let buffer = try #require(made)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for (plane, values) in [[y], [cb, cr]].enumerated() {
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
            for sample in 0..<CVPixelBufferGetWidthOfPlane(buffer, plane) * values.count {
                base.storeBytes(of: values[sample % values.count], toByteOffset: row * stride + sample, as: UInt8.self)
            }
        }
    }
    return buffer
}

/// Every sample of `buffer`'s `plane`.
private func samples(of buffer: CVPixelBuffer, plane: Int) throws -> Set<UInt8> {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
    let width = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 1 : 2)
    return Set((0..<CVPixelBufferGetHeightOfPlane(buffer, plane)).flatMap { row in
        (0..<width).map { base.load(fromByteOffset: row * stride + $0, as: UInt8.self) }
    })
}

@MainActor
struct FrameNodeTests {
    private static func registered(
        _ type: some NodeType,
        capabilities: Set<Capability> = Capability.all
    ) throws -> (host: TestHost, type: TestNodeType?) {
        let host = try TestHost(NodeTypeModule.self, capabilities: capabilities)
        try host.activate()
        try #require(NodeTypeModule.registry).register(type)
        return (host, host.nodeType("frames"))
    }

    @Test func frameTypesNeedFrameNode() throws {
        let host = try TestHost(NodeTypeModule.self, capabilities: Capability.all.subtracting([.frameNode]))
        try host.activate()
        let registry = try #require(NodeTypeModule.registry)
        #expect(throws: ModuleError(.incompatible, "Flow lacks frame.node")) { try registry.register(FrameType { [] }) }
        #expect(host.nodeTypes.isEmpty)
    }

    @Test func frameNodesNeedTheirRuntimesCapability() throws {
        let type = try #require(Self.registered(FrameType { [Halving()] }, capabilities: Capability.all.subtracting([.frameNodeMetal4])).type)
        #expect(type.graph == .frame)
        #expect(throws: ModuleError(.incompatible, "Flow lacks frame.node.metal4")) { try type.makeFilterNodes() }
    }

    /// Each graph takes only its nodes, with Flow's messages.
    @Test func nodesOfTheOtherGraphAreRefused() throws {
        let frame = try #require(Self.registered(FrameType { [RecordingType.Plain(id: "com.example.sample.frames")] }).type)
        #expect(throws: ModuleError(.failed, "a Display Graph node for a node type of the Frame Graph")) { try frame.makeFilterNodes() }
        #expect(throws: ModuleError(.failed, "com.example.sample.frames is of the Frame Graph: call makeFilterNodes")) { try frame.make() }
        let plain = try #require(Self.registered(FrameType { [PlainFilter()] }).type)
        #expect(throws: ModuleError(.failed, "com.example.sample.plain is not a Metal4FilterNode")) { try plain.makeFilterNodes() }
        let display = try #require(Self.registered(FrameType(graph: .display) { [Halving()] }).type)
        #expect(throws: ModuleError(.failed, "a Frame Graph node for a node type of the Display Graph")) { try display.make() }
    }

    /// `output` starts as the input: a node that changes only the size keeps the rest; the frame rate must stay.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func prepareKeepsWhatTheNodeLeaves() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let input = StreamSpec(
            size: PixelSize(width: 64, height: 32), pixelFormat: .nv12, color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full),
            frameRate: Rational(24_000, 1001)
        )
        let node = try #require(Self.registered(FrameType { [Halving()] }).type?.makeFilterNodes().first)
        #expect(node.pixelFormats == [.nv12])
        var expected = input
        expected.size.width = 32
        #expect(try node.prepare(input: input, device: device) == expected)
        let changing = try #require(Self.registered(FrameType { [Halving(changesRate: true)] }).type?.makeFilterNodes().first)
        #expect(throws: ModuleError(.failed, "com.example.sample.halving raises the frame rate but does not read the next frame")) { try changing.prepare(
            input: input,
            device: device
        ) }
    }

    /// SPEC.md's `frame-inversion`: one frame-invert, which inverts every sample of an NV12 frame.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func sampleFrameInversionInverts() throws {
        let resources = try SampleResources()
        let host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
        let type = try #require(host.nodeType("frame-inversion"))
        #expect(type.title == "Frame Inversion" && type.graph == .frame && type.parameters.isEmpty)
        let nodes = try type.makeFilterNodes()
        #expect(nodes.map(\.id) == ["com.example.sample.frame-invert"])
        #expect(nodes.first?.pixelFormats == [.nv12, .p010])
        let output = try #require(nodes.first).run(nv12(width: 8, height: 4, y: 64, cb: 128, cr: 192))
        #expect(CVPixelBufferGetPixelFormatType(output) == VideoPixelFormat.nv12.rawValue)
        #expect(try samples(of: output, plane: 0) == [191])
        #expect(try samples(of: output, plane: 1) == [127, 63])
        #expect(host.logs.filter { ["frame_inversion_make", "frame_invert_prepare"].contains($0.message) }.count == 2)
    }

    // MARK: Window

    private static func node(_ node: Windowed, capabilities: Set<Capability> = Capability.all) throws -> TestFilterNode {
        let type = try #require(registered(FrameType { [node] }, capabilities: capabilities).type)
        return try #require(type.makeFilterNodes().first)
    }

    @Test func flowReadsTheWindow() throws {
        let interpolator = try Self.node(Windowed(FrameWindow(before: 1, after: 4), passesInputFrames: true))
        #expect(interpolator.window == FrameWindow(before: 1, after: 4) && interpolator.passesInputFrames)
        let single = try Self.node(Windowed())
        #expect(single.window == .single && !single.passesInputFrames)
    }

    /// The SDK refuses in `make`, as an older Flow would ignore the window; a node without one works there.
    @Test func windowsNeedTheirCapability() throws {
        let older = Capability.all.subtracting([.frameNodeWindow])
        let lacks = ModuleError(.incompatible, "Flow lacks frame.node.window")
        #expect(throws: lacks) { try Self.node(Windowed(FrameWindow(after: 1)), capabilities: older) }
        #expect(throws: lacks) { try Self.node(Windowed(FrameWindow(before: 1)), capabilities: older) }
        #expect(throws: lacks) { try Self.node(Windowed(passesInputFrames: true), capabilities: older) }
        #expect(try Self.node(Windowed(), capabilities: older).window == .single)
    }

    @Test func windowsNeedTheirCapabilityInUses() throws {
        let host = try TestHost(WindowlessModule.self)
        try host.activate()
        let type = try #require(host.nodeType("frames"))
        #expect(throws: ModuleError(
            .incompatible, "frame.node.window is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)"
        )) { try type.makeFilterNodes() }
    }

    @Test(arguments: [(5, 0), (0, 5), (-1, 0)]) func windowsHaveALimit(_ before: Int, _ after: Int) {
        let problem = "com.example.sample.windowed reads more than 4 frames before or after"
        #expect(throws: ModuleError(.failed, problem)) { try Self.node(Windowed(FrameWindow(before: before, after: after))) }
    }

    /// Only a node that reads the next frame raises a frame rate, only a known one, and never lowers it.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func prepareRaisesTheFrameRate() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let input = StreamSpec(size: PixelSize(width: 64, height: 32), pixelFormat: .nv12, frameRate: Rational(24_000, 1001))
        func prepare(_ window: FrameWindow, _ rate: Rational, _ input: StreamSpec) throws -> Rational? {
            try Self.node(Windowed(window, rate: rate)).prepare(input: input, device: device).frameRate
        }
        #expect(try prepare(FrameWindow(after: 1), Rational(60_000, 1001), input) == Rational(60_000, 1001))
        #expect(throws: ModuleError(.failed, "com.example.sample.windowed raises the frame rate but does not read the next frame")) {
            try prepare(FrameWindow(before: 1), Rational(60, 1), input)
        }
        #expect(throws: ModuleError(.failed, "com.example.sample.windowed lowers the frame rate")) {
            try prepare(FrameWindow(after: 1), Rational(23, 1), input)
        }
        var unknown = input
        unknown.frameRate = nil
        #expect(throws: ModuleError(.failed, "com.example.sample.windowed changes the frame rate from or to an unknown one")) {
            try prepare(FrameWindow(after: 1), Rational(60, 1), unknown)
        }
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func segmentsPassTheWindow() throws {
        let node = Windowed(FrameWindow(before: 1, after: 1))
        let frame = try nv12(width: 8, height: 4, y: 64, cb: 128, cr: 192)
        let segment = try Self.node(node).makeSegment(input: frame, frameRate: Rational(24, 1))
        #expect(segment.output == StreamSpec(size: PixelSize(width: 8, height: 4), pixelFormat: .nv12, frameRate: Rational(24, 1)))
        let frames = [frame, frame, frame]
        _ = try segment.encode(frames, indices: [1, 1, 2])
        _ = try segment.encode(frames, indices: [1, 2, 4], position: 0.25)
        #expect(node.indices == [[1, 1, 2], [1, 2, 4]] && node.positions == [0, 0.25])
        for wrong in [[1, 2], [2, 1, 3]] as [[UInt64]] {
            #expect(throws: ModuleError(.failed, "pass 3 frames, with an index each in increasing order")) { try segment.encode(frames, indices: wrong) }
        }
        #expect(throws: ModuleError(.failed, "position 1.0 is not in 0..<1")) { try segment.encode(frames, position: 1) }
        #expect(throws: ModuleError(.failed, "a frame of another size or layout than the segment's input")) {
            try segment.encode([frame, frame, nv12(width: 4, height: 4, y: 0, cb: 0, cr: 0)])
        }
    }

    /// A node that caches by index sees new frames unless the test repeats an index; `run` has one frame.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func indicesAreNewByDefault() throws {
        let node = Windowed(FrameWindow(before: 1, after: 1))
        let frame = try nv12(width: 8, height: 4, y: 64, cb: 128, cr: 192)
        let test = try Self.node(node)
        let segment = try test.makeSegment(input: frame)
        for _ in 0..<2 {
            _ = try segment.encode([frame, frame, frame])
        }
        _ = try segment.encodeAllocations([frame, frame, frame], indices: [5, 5, 7])
        let indices = node.indices
        let steps = indices.map { encode in encode.map { $0 - encode[0] } }
        #expect(steps == [[0, 1, 2], [0, 1, 2], [0, 0, 2], [0, 0, 2]])
        #expect(zip(indices, indices.dropFirst()).allSatisfy { $1[0] > $0[2] + 1 }, "\(indices)")
        _ = try test.run(frame)
        #expect(node.indices.last.map { Set($0).count } == 1)
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func countsTheAllocationsOfEncode() throws {
        let frame = try nv12(width: 8, height: 4, y: 64, cb: 128, cr: 192)
        let frames = [CVPixelBuffer](repeating: frame, count: 9)
        let window = FrameWindow(before: 4, after: 4)
        #expect(try Self.node(Windowed(window)).makeSegment(input: frame).encodeAllocations(frames) == 0)
        #expect(try Self.node(Windowed(window, allocates: true)).makeSegment(input: frame).encodeAllocations(frames) > 0)
    }

    /// SPEC.md's `frame-blend`: mixes the current frame and the next at the output's position, to twice the frame rate.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func sampleFrameBlendInterpolates() throws {
        let resources = try SampleResources()
        let host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
        let type = try #require(host.nodeType("frame-blend"))
        #expect(type.title == "Frame Blend" && type.graph == .frame && type.parameters.isEmpty)
        let node = try #require(type.makeFilterNodes().first)
        #expect(node.id == "com.example.sample.frame-blend" && node.pixelFormats == [.nv12, .p010])
        #expect(node.window == FrameWindow(after: 1) && node.passesInputFrames)
        let first = try nv12(width: 8, height: 4, y: 40, cb: 80, cr: 120)
        let second = try nv12(width: 8, height: 4, y: 80, cb: 120, cr: 40)
        let segment = try node.makeSegment(input: first, frameRate: Rational(24, 1))
        #expect(segment.output.frameRate == Rational(48, 1))
        for (position, planes) in [(0.5, [[60], [100, 80]]), (0.25, [[50], [90, 100]])] as [(Double, [Set<UInt8>])] {
            let (output, time) = try segment.encode([first, second], indices: [1, 2], position: position)
            #expect(try planes == [samples(of: output, plane: 0), samples(of: output, plane: 1)])
            #expect(time > .zero)
        }
        #expect(host.logs.map(\.message).filter { $0.hasPrefix("frame_blend_") } == [
            "frame_blend_make", "frame_blend_prepare",
            "frame_blend_encode", "frame_blend_window 2", "frame_blend_position 500", "frame_blend_index_step 1",
            "frame_blend_encode", "frame_blend_window 2", "frame_blend_position 250", "frame_blend_index_step 1",
        ])
    }

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func gpuTimesRunEveryFrame() throws {
        let resources = try SampleResources()
        let host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
        let node = try #require(host.nodeType("frame-inversion")?.makeFilterNodes().first)
        let times = try node.gpuTimes(nv12(width: 64, height: 64, y: 64, cb: 128, cr: 192), frames: 3)
        #expect(times.count == 3 && times.allSatisfy { $0 > .zero && $0 < .seconds(1) }, "\(times)")
    }
}
