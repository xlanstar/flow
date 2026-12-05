import CoreVideo
import Darwin
import Dispatch
public import FlowMedia
public import FlowModuleAPI
public import Synchronization

public struct MockVideoDecoderFactory: VideoDecoderFactory {
    public var id: String
    public var support: DecoderSupport
    public var failsToMake: Bool
    /// Throws from `decode` after this many packets.
    public var failsAfterPackets: Int?
    /// Throws `VideoDecoderError.resetRequired` instead of decoding the packets with these 1-based counts (per decoder).
    public var resetsAtPackets: Set<Int>
    /// The one layout it outputs; declined when not accepted, unless `ignoresAccepting`.
    public var outputFormat: VideoPixelFormat
    public var outputIsNative: Bool
    /// Outputs `outputFormat` whatever it is offered, breaking the negotiation.
    public var ignoresAccepting: Bool
    /// Frames each decoder holds back (`VideoDecoder.outputDelay`), all pushed at once by `drain`.
    public var outputDelay: Int
    /// `VideoDecoder.usesHeldFrames` of its decoders.
    public var usesHeldFrames: Bool
    /// `decode` of the packet with this 1-based count (per decoder) waits for the gate before it outputs.
    public var decodeGate: (packet: Int, gate: MockGate)?
    public let counters = Counters()

    public final class Counters: Sendable {
        public let packets = Atomic<Int>(0)
        /// Decoders made, released or not.
        public let makes = Atomic<Int>(0)
        /// Decoders made and not yet released.
        public let live = Atomic<Int>(0)
        public let flushes = Atomic<Int>(0)
        public let resets = Atomic<Int>(0)
        /// Decoders made with `makeBackground`.
        public let backgroundMakes = Atomic<Int>(0)
        /// `heldFrames` of the latest `make`.
        public let heldFrames = Atomic<Int>(0)
    }

    public init(
        id: String,
        support: DecoderSupport = .hardware,
        failsToMake: Bool = false,
        failsAfterPackets: Int? = nil,
        resetsAtPackets: Set<Int> = [],
        outputFormat: VideoPixelFormat = .nv12,
        outputIsNative: Bool = true,
        ignoresAccepting: Bool = false,
        outputDelay: Int = 0,
        usesHeldFrames: Bool = true,
        decodeGate: (packet: Int, gate: MockGate)? = nil
    ) {
        self.id = id
        self.support = support
        self.failsToMake = failsToMake
        self.failsAfterPackets = failsAfterPackets
        self.resetsAtPackets = resetsAtPackets
        self.outputFormat = outputFormat
        self.outputIsNative = outputIsNative
        self.ignoresAccepting = ignoresAccepting
        self.outputDelay = outputDelay
        self.usesHeldFrames = usesHeldFrames
        self.decodeGate = decodeGate
    }

    public func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        if case .none = support { return support }
        return accepts(accepting) ? support : .none(reason: "no accepted layout for \(outputFormat)")
    }

    public func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        if failsToMake { throw MockError(description: "\(id) cannot decode") }
        guard accepts(accepting) else { throw MockError(description: "no accepted layout for \(outputFormat)") }
        counters.heldFrames.store(heldFrames, ordering: .relaxed)
        counters.makes.wrappingAdd(1, ordering: .relaxed)
        return try MockVideoDecoder(
            sink: sink, outputFormat: outputFormat, outputIsNative: outputIsNative, outputDelay: outputDelay, usesHeldFrames: usesHeldFrames,
            failsAfterPackets: failsAfterPackets, resetsAtPackets: resetsAtPackets, decodeGate: decodeGate, counters: counters
        )
    }

    public func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        let decoder = try make(format, accepting: accepting, heldFrames: heldFrames, sink: sink)
        counters.backgroundMakes.wrappingAdd(1, ordering: .relaxed)
        return decoder
    }

    private func accepts(_ accepting: Set<VideoPixelFormat>) -> Bool {
        ignoresAccepting || accepting.contains(outputFormat)
    }
}

/// Pushes one IOSurface-backed 64×36 frame in `outputFormat` per packet, `outputDelay` packets later.
final class MockVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputIsNative: Bool
    let outputDelay: Int
    let usesHeldFrames: Bool
    private let sink: any FrameSink
    /// Frames held back, oldest first; capacity `outputDelay`.
    private var delayed: [VideoFrame] = []
    private let buffer: CVPixelBuffer
    private let failsAfterPackets: Int?
    private let resetsAtPackets: Set<Int>
    private let decodeGate: (packet: Int, gate: MockGate)?
    private let counters: MockVideoDecoderFactory.Counters
    private var count = 0

    init(
        sink: any FrameSink,
        outputFormat: VideoPixelFormat,
        outputIsNative: Bool,
        outputDelay: Int,
        usesHeldFrames: Bool,
        failsAfterPackets: Int?,
        resetsAtPackets: Set<Int>,
        decodeGate: (packet: Int, gate: MockGate)?,
        counters: MockVideoDecoderFactory.Counters
    ) throws {
        self.sink = sink
        self.outputFormat = outputFormat
        self.outputIsNative = outputIsNative
        self.outputDelay = outputDelay
        self.usesHeldFrames = usesHeldFrames
        delayed.reserveCapacity(outputDelay + 1)
        self.failsAfterPackets = failsAfterPackets
        self.resetsAtPackets = resetsAtPackets
        self.decodeGate = decodeGate
        self.counters = counters
        buffer = try makeMockPixelBuffer(outputFormat)
        counters.live.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        counters.live.wrappingSubtract(1, ordering: .relaxed)
    }

    func decode(_ packet: Packet) throws {
        count += 1
        if let decodeGate, decodeGate.packet == count { decodeGate.gate.pass() }
        if let failsAfterPackets, count > failsAfterPackets { throw MockError(description: "corrupt") }
        if resetsAtPackets.contains(count) {
            counters.resets.wrappingAdd(1, ordering: .relaxed)
            throw VideoDecoderError.resetRequired
        }
        counters.packets.wrappingAdd(1, ordering: .relaxed)
        delayed.append(VideoFrame(
            pixelBuffer: buffer,
            pts: packet.pts ?? .zero,
            duration: packet.duration ?? MediaTime(value: 1, timescale: 30),
            color: .bt709,
            geometry: .identity,
            generation: packet.generation
        ))
        if delayed.count > outputDelay { sink.push(delayed.removeFirst()) }
    }

    func drain() throws {
        for frame in delayed { sink.push(frame) }
        delayed.removeAll(keepingCapacity: true)
    }

    func flush() {
        delayed.removeAll(keepingCapacity: true)
        counters.flushes.wrappingAdd(1, ordering: .relaxed)
    }
}

/// An IOSurface-backed buffer, as decoders output.
func makeMockPixelBuffer(
    _ format: VideoPixelFormat,
    size: PixelSize = PixelSize(width: 64, height: 36),
    range: ColorRange = .limited
) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, size.width, size.height, format.cvPixelFormat(range: range),
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
    guard let buffer else { throw MockError(description: "pixel buffer") }
    return buffer
}

public struct MockAudioDecoderFactory: AudioDecoderFactory {
    public var id: String
    public var failsToMake: Bool
    /// Throws from `decode` after this many packets.
    public var failsAfterPackets: Int?
    /// `make` waits for it.
    public var makeGate: MockGate?
    /// Packs any codec for passthrough into 48 kHz stereo bursts: the same samples as decoding.
    public var packs: Bool
    /// Throws from a packer's `decode` after this many packets.
    public var packerFailsAfterPackets: Int?
    public let counters = Counters()

    public final class Counters: Sendable {
        /// Decoders made, released or not.
        public let makes = Atomic<Int>(0)
        /// Decoders made and not yet released.
        public let live = Atomic<Int>(0)
        /// Output format of each decoder made, in order.
        public let outputs = Mutex<[PCMFormat]>([])
        /// Kernel ids of the threads that called `decode`.
        public let decodeThreads = Mutex<Set<UInt64>>([])
    }

    public init(
        id: String = "mock-audio-decoder",
        failsToMake: Bool = false,
        failsAfterPackets: Int? = nil,
        makeGate: MockGate? = nil,
        packs: Bool = false,
        packerFailsAfterPackets: Int? = nil
    ) {
        self.id = id
        self.failsToMake = failsToMake
        self.failsAfterPackets = failsAfterPackets
        self.makeGate = makeGate
        self.packs = packs
        self.packerFailsAfterPackets = packerFailsAfterPackets
    }

    public func support(for format: AudioFormat) -> DecoderSupport { .software }

    public func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        packs ? Self.bursts(of: format.codec) : nil
    }

    public static func bursts(of codec: CodecID) -> PCMFormat {
        PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: codec)
    }

    public func make(_ format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws -> any AudioDecoder {
        makeGate?.pass()
        if failsToMake { throw MockError(description: "\(id) cannot decode") }
        counters.outputs.withLock { $0.append(output) }
        let failsAfterPackets = output.passthrough == nil ? failsAfterPackets : packerFailsAfterPackets
        return MockAudioDecoder(output: output, sink: sink, counters: counters, failsAfterPackets: failsAfterPackets)
    }
}

/// Writes one `MockMedia.audioPacketFrames` block per packet: ±0.25 alternating each frame, so the peak is 0.25 and the
/// loudness measurable (not DC).
final class MockAudioDecoder: AudioDecoder {
    /// Strong, as the contract allows, so a sink that kept its decoder would leak both.
    private let sink: any PCMSink
    private let counters: MockAudioDecoderFactory.Counters
    private let failsAfterPackets: Int?
    private var count = 0
    private var samples: [Float]

    init(output: PCMFormat, sink: any PCMSink, counters: MockAudioDecoderFactory.Counters, failsAfterPackets: Int?) {
        self.sink = sink
        self.counters = counters
        self.failsAfterPackets = failsAfterPackets
        samples = (0..<Int(MockMedia.audioPacketFrames)).flatMap { frame in
            Array(repeating: frame.isMultiple(of: 2) ? Float(0.25) : -0.25, count: output.channelCount)
        }
        counters.live.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        counters.live.wrappingSubtract(1, ordering: .relaxed)
    }

    func decode(_ packet: Packet) throws {
        count += 1
        var thread: UInt64 = 0
        pthread_threadid_np(nil, &thread)
        counters.decodeThreads.withLock { _ = $0.insert(thread) }
        if let failsAfterPackets, count > failsAfterPackets { throw MockError(description: "corrupt") }
        samples.withUnsafeBufferPointer { sink.write($0, pts: packet.pts) }
    }

    func drain() throws {}
    func flush() {}
}

/// Holds callers of `pass()` until `open()`, so a test can act while a `make` is in progress.
public final class MockGate: Sendable {
    /// Calls of `pass()` so far, including those waiting.
    public let arrivals = Atomic<Int>(0)
    private let opened = Atomic<Bool>(false)
    private let semaphore = DispatchSemaphore(value: 0)

    public init() {}

    /// Lets waiting and later callers through.
    public func open() {
        opened.store(true, ordering: .releasing)
        semaphore.signal()
    }

    func pass() {
        arrivals.wrappingAdd(1, ordering: .relaxed)
        guard !opened.load(ordering: .acquiring) else { return }
        semaphore.wait()
        // Passes the signal on to the next waiter.
        semaphore.signal()
    }
}
