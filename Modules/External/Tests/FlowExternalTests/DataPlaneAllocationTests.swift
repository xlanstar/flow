@testable import FlowExternal
@testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Testing

/// The adapters add no allocation per packet or frame to what the module makes (docs/benchmark.md#抽象化稅): the module
/// here reuses its packet buffer, reference, and pixel buffer, the sinks keep nothing, and the node only records.
@MainActor
struct DataPlaneAllocationTests {
    @Test func readingDecodingAndPushingAllocateNothing() async throws {
        let module = try await ActivatedModule()
        let demuxer = try module.demuxers.make(module.open("test://static"), opener: NoMediaOpener())
        demuxer.setEnabledTracks([0, 1])
        let video = try module.videoDecoders.make(
            VideoFormat(codec: CodecID("flowtest"), chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 64, height: 48)),
            accepting: [.nv12], heldFrames: 4, sink: DiscardingFrameSink()
        )
        let audio = try module.audioDecoders.make(
            AudioFormat(codec: CodecID("flowtest-pcm"), sampleRate: 48_000, channelLayout: .stereo),
            output: PCMFormat(sampleRate: 48_000, channelCount: 2), sink: DiscardingPCMSink()
        )
        let pushed = PacketBytes(Array("P000".utf8))
        let videoPacket = pushed.packet()
        let audioPacket = PacketBytes([51, 1, 0, 0]).packet(track: 1)
        // Warm up: the reused pixel buffer, and lazily made statics.
        _ = try demuxer.readPacket()
        try video.decode(videoPacket)
        try audio.decode(audioPacket)

        var packets = 0
        let allocations = try module.fixture.allocations {
            // Not `for … in 0..<n`: unoptimized, its iterator allocates.
            var round = 0
            while round < 200 {
                round += 1
                if try demuxer.readPacket() != nil { packets += 1 }
                try video.decode(videoPacket)
                try audio.decode(audioPacket)
            }
        }
        try #require(allocations != nil, "another malloc logger is installed")
        #expect(packets == 200)
        #expect(allocations == 0)
    }

    /// What the Render thread does with a module's node: encode it each frame, and maybe let go of it last.
    @Test(.requiresMetal4, .timeLimit(.minutes(1))) func encodingAndReleasingNodesAllocateNothing() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        var registrar: RecordingComponentRegistrar? = RecordingComponentRegistrar()
        let module = NativeModule(bundle: fixture.bundle)
        try module.activate(#require(registrar).context)
        var probe: (any Metal4ShaderNode)? = try #require(registrar?.node("com.example.synthetic.probe") as? any Metal4ShaderNode)
        try Self.expectEncodingAllocatesNothing(#require(probe), in: fixture, scratch: 2)
        #expect(fixture.counter("probe_textures") == 1)

        // The last reference goes here, as on the Render thread: `destroy` waits for the main run loop.
        module.deactivate()
        registrar = nil
        let releasing = fixture.allocations { probe = nil }
        #expect(releasing == 0)
        #expect(fixture.counter("node_destroy") == 0)
        while fixture.counter("node_destroy") < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The SDK's bridge adds none either.
    @Test(.requiresMetal4) func encodingSDKNodesAllocatesNothing() async throws {
        let module = try await ActivatedSDKModule()
        // The SDK's probe also reads the last scratch texture's width.
        try Self.expectEncodingAllocatesNothing(
            #require(module.registrar.node("com.example.sdk.probe") as? any Metal4ShaderNode),
            in: module.fixture,
            scratch: 2004
        )
    }

    /// Encodes a probe node 200 times, with two bindings and two scratch textures, and checks what it recorded, `scratch`
    /// as `probe_scratch`.
    private static func expectEncodingAllocatesNothing(_ probe: any Metal4ShaderNode, in fixture: TestModule, scratch expected: Int64) throws {
        let runner = try NodePassRunner()
        let input = try runner.texture(width: 4, height: 4)
        let output = try runner.texture(width: 8, height: 4)
        let bindings = try Metal4NodeBindings([
            Metal4NodeBindings.Entry(source: .decoded(0), transform: .identity, multiplier: 1),
            Metal4NodeBindings.Entry(source: .decoded(1), transform: TextureTransform(offset: SIMD2(0, 0.5)), multiplier: 1.5),
        ], source: runner.decodedPlanes(), resources: nil)
        let scratch = try [runner.texture(width: 1, height: 1), runner.texture(width: 4, height: 4)]
        let pass = runner.pass(
            input: input, output: output, inputTransform: TextureTransform(offset: SIMD2(0.25, 0)), inputMultiplier: 2,
            headroom: 4, bindings: bindings, scratch: scratch, frame: 7
        )
        let encoder = try runner.begin(textures: [input, output] + scratch)
        // Warm up: lazily made statics.
        probe.encode(encoder, pass: pass)
        let allocations = fixture.allocations {
            // Not `for … in 0..<n`: unoptimized, its iterator allocates.
            var round = 0
            while round < 200 {
                round += 1
                probe.encode(encoder, pass: pass)
            }
        }
        try runner.end(encoder, commits: false)
        try #require(allocations != nil, "another malloc logger is installed")
        #expect(allocations == 0)
        let recorded: [(String, Int64)] = [
            ("probe_encode", 201), ("probe_bindings", 2), ("probe_binding_offset_y", 500), ("probe_binding_multiplier", 1500),
            ("probe_input_offset_x", 250), ("probe_input_multiplier", 2000), ("probe_uniforms", Int64(Metal4NodePass.uniformLength)),
            ("probe_headroom", 4000), ("probe_frame_info_length", Int64(Metal4NodePass.frameInfoLength)), ("probe_frame", 7),
        ]
        for (name, value) in recorded {
            #expect(fixture.counter(name) == value, "\(name)")
        }
        #expect(fixture.counter("probe_scratch") == expected)
    }
}
