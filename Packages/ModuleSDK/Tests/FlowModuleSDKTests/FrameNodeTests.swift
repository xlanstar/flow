import CoreVideo
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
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
        #expect(throws: ModuleError(.failed, "com.example.sample.halving changes the frame rate")) { try changing.prepare(input: input, device: device) }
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

    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func gpuTimesRunEveryFrame() throws {
        let resources = try SampleResources()
        let host = try TestHost(SampleModule.self, resources: resources.directory)
        try host.activate()
        let node = try #require(host.nodeType("frame-inversion")?.makeFilterNodes().first)
        let times = try node.gpuTimes(nv12(width: 64, height: 64, y: 64, cb: 128, cr: 192), frames: 3)
        #expect(times.count == 3 && times.allSatisfy { $0 > .zero && $0 < .seconds(1) }, "\(times)")
    }
}
