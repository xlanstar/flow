import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import IOSurface
import os
import Synchronization

/// The module's FlowVideoDecoderFactory as a VideoDecoderFactory.
struct NativeVideoDecoderFactory: VideoDecoderFactory {
    let id: String
    let factory: ModuleObject<FlowVideoDecoderFactory>

    init(info: ComponentInfo, factory: ModuleObject<FlowVideoDecoderFactory>) throws(NativeModuleError) {
        guard factory.vtable.support != nil else { throw .missingFunction("FlowVideoDecoderFactory.support") }
        guard factory.vtable.make != nil else { throw .missingFunction("FlowVideoDecoderFactory.make") }
        id = info.id
        self.factory = factory
    }

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        let vtable = factory.vtable
        let types = accepting.map { $0.cvPixelFormat(range: .limited) }
        let (code, message) = withFlowVideoFormat(format) { flow in
            types.withUnsafeBufferPointer { types in
                withModuleError { vtable.support?(vtable.ctx, flow, types.baseAddress, UInt32(types.count), $0) ?? FLOW_SUPPORT_NONE }
            }
        }
        return DecoderSupport(code, reason: message)
    }

    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try make(format, accepting: accepting, heldFrames: heldFrames, sink: sink, background: false)
    }

    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try make(format, accepting: accepting, heldFrames: heldFrames, sink: sink, background: true)
    }

    private func make(
        _ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink, background: Bool
    ) throws(NativeModuleError) -> NativeVideoDecoder {
        let vtable = factory.vtable
        let types = accepting.map { $0.cvPixelFormat(range: .limited) }
        let bridge = FrameSinkBridge(sink)
        var decoder = FlowVideoDecoder.empty()
        let (code, message) = withFlowVideoFormat(format) { flow in
            types.withUnsafeBufferPointer { types in
                var configuration = FlowVideoDecoderConfiguration.empty()
                configuration.format = flow
                configuration.accepting = types.baseAddress
                configuration.accepting_count = UInt32(types.count)
                configuration.held_frames = Int32(clamping: heldFrames)
                configuration.background = background ? 1 : 0
                return withModuleError { vtable.make?(vtable.ctx, &configuration, bridge.vtable, &decoder, $0) ?? FLOW_ERROR_FAILED }
            }
        }
        guard code == FLOW_OK else { throw .failed(code: code, message: message) }
        return try NativeVideoDecoder(decoder, accepting: accepting, sink: bridge, factory: factory)
    }
}

extension DecoderSupport {
    /// From a `support` function's FLOW_SUPPORT_* and reason.
    init(_ code: Int32, reason: String) {
        self = switch code {
        case FLOW_SUPPORT_HARDWARE: .hardware
        case FLOW_SUPPORT_SOFTWARE: .software
        default: .none(reason: reason.isEmpty ? "not supported" : reason)
        }
    }
}

/// The module's FlowVideoDecoder as a VideoDecoder.
final class NativeVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputIsNative: Bool
    let outputDelay: Int
    private let vtable: FlowVideoDecoder
    // Valid until the decoder is destroyed, by the ABI.
    private let sink: FrameSinkBridge
    private let factory: ModuleObject<FlowVideoDecoderFactory>

    init(
        _ vtable: FlowVideoDecoder,
        accepting: Set<VideoPixelFormat>,
        sink: FrameSinkBridge,
        factory: ModuleObject<FlowVideoDecoderFactory>
    ) throws(NativeModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let failure: NativeModuleError? = if vtable.output_format == nil {
            .missingFunction("FlowVideoDecoder.output_format")
        } else if vtable.decode == nil {
            .missingFunction("FlowVideoDecoder.decode")
        } else if vtable.drain == nil {
            .missingFunction("FlowVideoDecoder.drain")
        } else if vtable.flush == nil {
            .missingFunction("FlowVideoDecoder.flush")
        } else {
            nil
        }
        let type = vtable.output_format?(vtable.ctx) ?? 0
        let format = VideoPixelFormat(cvPixelFormat: type)
        let delay = Int(vtable.output_delay?(vtable.ctx) ?? 0)
        if let error = failure ?? Self.check(format, type: type, accepting: accepting, delay: delay) {
            vtable.destroy?(vtable.ctx)
            throw error
        }
        // swiftlint:disable:next force_unwrapping - `check` returned no error.
        outputFormat = format!
        outputIsNative = (vtable.output_is_native?(vtable.ctx) ?? 1) != 0
        outputDelay = delay
        self.vtable = vtable
        self.sink = sink
        self.factory = factory
        sink.expect(outputFormat)
    }

    private static func check(_ format: VideoPixelFormat?, type: UInt32, accepting: Set<VideoPixelFormat>, delay: Int) -> NativeModuleError? {
        guard let format, accepting.contains(format) else { return .invalid("output format \(type) is not accepted") }
        guard (0...VideoDecoderLimits.maxOutputDelay).contains(delay) else { return .invalid("output delay \(delay)") }
        return nil
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    var framesInFlight: Int {
        Int(vtable.frames_in_flight?(vtable.ctx) ?? 0)
    }

    func decode(_ packet: Packet) throws {
        let vtable = vtable
        var flow = FlowPacket(borrowing: packet)
        let (code, message) = withModuleError { vtable.decode?(vtable.ctx, &flow, $0) ?? FLOW_ERROR_FAILED }
        if code != FLOW_OK { throw Self.failure(code, message) }
    }

    func drain() throws {
        let vtable = vtable
        let (code, message) = withModuleError { vtable.drain?(vtable.ctx, $0) ?? FLOW_ERROR_FAILED }
        if code != FLOW_OK { throw Self.failure(code, message) }
    }

    func flush() {
        vtable.flush?(vtable.ctx)
    }

    // Off the per-packet path.
    @inline(never)
    private static func failure(_ code: Int32, _ message: String) -> any Error {
        code == FLOW_ERROR_RESET_REQUIRED ? VideoDecoderError.resetRequired : NativeModuleError.failed(code: code, message: message)
    }
}

/// A FrameSink as the FlowFrameSink a decoder pushes to: checks each frame and converts it without allocating.
final class FrameSinkBridge: Sendable {
    let sink: any FrameSink
    // Written only in init; afterwards only the module reads it.
    nonisolated(unsafe) let vtable: UnsafeMutablePointer<FlowFrameSink>
    /// The CoreVideo types of both ranges of the output format; 0 until `make` returned it.
    private let expected = Atomic<UInt64>(0)
    private let reported = Atomic<Bool>(false)

    init(_ sink: any FrameSink) {
        self.sink = sink
        vtable = .allocate(capacity: 1)
        var flow = FlowFrameSink.empty()
        flow.push = { ctx, frame in
            guard let frame else { return }
            FrameSinkBridge.from(ctx).push(FlowVideoFrame(reading: frame))
        }
        flow.frames_in_flight_did_decrease = { ctx in
            FrameSinkBridge.from(ctx).sink.framesInFlightDidDecrease()
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }

    func expect(_ format: VideoPixelFormat) {
        let limited = UInt64(format.cvPixelFormat(range: .limited)), full = UInt64(format.cvPixelFormat(range: .full))
        expected.store(limited << 32 | full, ordering: .relaxed)
    }

    private func push(_ frame: FlowVideoFrame) {
        guard let unmanaged = frame.pixel_buffer, let pts = frame.pts.mediaTime else { return reject("a frame without a buffer or time") }
        // Borrowed, by CF's Get rule: the frame retains the buffer, and the buffer its surface; only VideoFrame retains.
        // The surface's format is CoreVideo's; CVPixelBufferGetPixelFormatType looks it up in a dictionary, half the
        // adapter's cost per frame.
        let type = unmanaged._withUnsafeGuaranteedRef { buffer in
            CVPixelBufferGetIOSurface(buffer)?._withUnsafeGuaranteedRef { UInt64(IOSurfaceGetPixelFormat($0)) }
        }
        let expected = expected.load(ordering: .relaxed)
        guard let type, expected == 0 || type == expected >> 32 || type == expected & 0xFFFF_FFFF else {
            return reject("a frame not IOSurface-backed in the output format")
        }
        sink.push(VideoFrame(
            pixelBuffer: unmanaged.takeUnretainedValue(),
            pts: pts,
            duration: frame.duration.mediaTime ?? .zero,
            color: ColorInfo(
                primaries: frame.color_primaries, transfer: frame.color_transfer, matrix: frame.color_matrix,
                range: frame.color_range, chromaLocation: frame.chroma_location
            ),
            geometry: FrameGeometry(
                rotation: frame.rotation, mirrored: frame.mirrored,
                pixelAspectNumerator: frame.pixel_aspect_numerator, pixelAspectDenominator: frame.pixel_aspect_denominator
            ),
            generation: frame.generation
        ))
    }

    /// Drops a frame outside the ABI, logging the first. The core may be waiting on the frame, as for one dropped.
    @inline(never)
    private func reject(_ reason: String) {
        sink.framesInFlightDidDecrease()
        guard !reported.exchange(true, ordering: .relaxed) else { return }
        FlowLog.decode.publish(.error, "external video decoder dropped \(reason)")
    }

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> FrameSinkBridge {
        // swiftlint:disable:next force_unwrapping - Flow sets ctx; a module passes back what it was given.
        Unmanaged<FrameSinkBridge>.fromOpaque(ctx!).takeUnretainedValue()
    }
}
