import Benchmark
import CoreVideo
import FlowExternal
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation

func externalModuleBenchmarks() {
    // The abstraction tax of a third-party module (docs/benchmark.md#abstraction-tax): one decoder per packet, registered
    // directly as a Swift module does, and the same decoder in C behind the C ABI (`flow_module.h`), loaded from a
    // .flowmodule as Flow loads one. Each pushes a pixel buffer it reuses, so the difference is the adapters: the packet
    // as a FlowPacket, the call through the vtable, and the FlowVideoFrame back as a VideoFrame.
    let factories: [(String, @MainActor @Sendable () throws -> any VideoDecoderFactory)] = [
        ("SyntheticDecoder.decode.direct", { DirectDecoderFactory() }),
        ("SyntheticDecoder.decode.cABI", SyntheticModuleBundle.videoDecoderFactory),
    ]
    for (name, makeFactory) in factories {
        Benchmark(name, configuration: hotPathConfiguration(.kilo)) { benchmark async throws in
            let factory = try await MainActor.run { try makeFactory() }
            let format = VideoFormat(codec: CodecID("flowtest"), chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 64, height: 48))
            let sink = StubSink()
            let decoder = try factory.make(format, accepting: [.nv12], heldFrames: 4, sink: sink)
            let bytes = PacketBuffer(count: 64)
            bytes.bytes.storeBytes(of: UInt8(ascii: "P"), as: UInt8.self)
            let packet = bytes.packet()
            // The first packet makes the pixel buffer both reuse.
            try decoder.decode(packet)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                try decoder.decode(packet)
            }
            benchmark.stopMeasurement()
            withExtendedLifetime((decoder, bytes, sink)) {}
        }
    }
}

/// What SyntheticModule.c's video decoder does for a packet starting with `P`, in Swift: pushes the one pixel buffer it
/// reuses, with the packet's timing.
private struct DirectDecoderFactory: VideoDecoderFactory {
    let id = "direct"

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport { .software }

    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        DirectDecoder(sink: sink, size: format.size)
    }
}

private final class DirectDecoder: VideoDecoder {
    let outputFormat = VideoPixelFormat.nv12
    let outputIsNative = true
    let outputDelay = 1
    let framesInFlight = 0
    private let sink: any FrameSink
    private let size: PixelSize
    private var reused: CVPixelBuffer?

    init(sink: any FrameSink, size: PixelSize) {
        self.sink = sink
        self.size = size
    }

    func decode(_ packet: Packet) throws {
        guard packet.bytes.first == UInt8(ascii: "P") else { throw CocoaError(.featureUnsupported) }
        let buffer = reused ?? makePixelBuffer(width: size.width, height: size.height)
        reused = buffer
        sink.push(VideoFrame(
            pixelBuffer: buffer, pts: packet.pts ?? .zero, duration: packet.duration ?? .zero, color: .bt709, geometry: .identity, generation: packet.generation
        ))
    }

    func drain() throws {}
    func flush() {}
}

/// Stands in for the core's `VideoFrameSink` (`VideoFrameSink.push` measures it).
private final class StubSink: FrameSink, @unchecked Sendable {
    func push(_ frame: VideoFrame) {
        blackHole(frame.pts)
    }

    func framesInFlightDidDecrease() {}
}

/// `Modules/External/TestModules/SyntheticModule.c` with its nodes (`TEST_NODE`) built with clang into a `.flowmodule` in
/// a temporary directory, with FlowMetal's Invert.metal and InvertSample.metal as Contents/Resources/Invert.metallib, and signed ad hoc, as
/// authors' tools do.
enum SyntheticModuleBundle {
    static let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardizedFileURL

    /// Activated once: each sample runs the benchmark's closure again.
    @MainActor private static var registrar: RecordingComponentRegistrar?

    /// The module's video decoder factory, through `NativeModule` as `--module` loads it.
    @MainActor
    static func videoDecoderFactory() throws -> any VideoDecoderFactory {
        guard let factory = try activated().videoDecoders.first else { throw BundleError(message: "no video decoder") }
        return factory
    }

    /// The module's `invert`, FlowMetal's `InvertNode` in Objective-C behind the C ABI.
    @MainActor
    static func invertNode() throws -> any ShaderNode {
        guard let node = try activated().renderNodes.first(where: { $0.descriptor.id == "com.example.synthetic.invert" }) as? any ShaderNode else {
            throw BundleError(message: "no invert node")
        }
        return node
    }

    @MainActor
    private static func activated() throws -> RecordingComponentRegistrar {
        if let registrar { return registrar }
        let root = FileManager.default.temporaryDirectory.appending(path: "Micro-\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let manifest = ["id": "com.example.synthetic", "name": "Synthetic", "version": "1.0.0", "abi": 0] as [String: Any]
        try JSONSerialization.data(withJSONObject: manifest).write(to: root.appending(path: "Contents/flowmodule.json"))
        let binary = root.appending(path: "Contents/MacOS/Module.dylib").path
        let testModules = sources.appending(path: "Modules/External/TestModules")
        try run("clang", [
            "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=26.0", "-std=c11", "-O2", "-DTEST_NODE", "-fobjc-arc",
            "-I", sources.appending(path: "Packages/ModuleSDK/Sources/FlowModuleABI/include").path,
            "-framework", "CoreVideo", "-framework", "CoreFoundation", "-framework", "Foundation", "-framework", "Metal",
            "-o", binary, testModules.appending(path: "SyntheticModule.c").path, testModules.appending(path: "SyntheticNode.m").path,
        ])
        try run("codesign", ["--force", "--sign", "-", binary])
        try run("metal", [
            "-std=metal4.0", "-o", resources.appending(path: "Invert.metallib").path,
            sources.appending(path: "Modules/Metal/Shaders/Invert.metal").path, testModules.appending(path: "InvertSample.metal").path,
        ])
        let installed = InstalledModules(directory: root.appending(path: "Installed Modules", directoryHint: .isDirectory))
        guard let module = installed.modules(development: [root]).first else { throw BundleError(message: "the bundle does not read") }
        let registrar = RecordingComponentRegistrar()
        try module.make().activate(registrar.context)
        self.registrar = registrar
        return registrar
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = [tool] + arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BundleError(message: "\(tool) failed") }
    }

    struct BundleError: Error {
        let message: String
    }
}
