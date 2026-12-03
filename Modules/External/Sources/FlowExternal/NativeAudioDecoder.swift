import FlowMedia
import FlowModuleABI
import FlowModuleAPI

/// The module's FlowAudioDecoderFactory as an AudioDecoderFactory.
struct NativeAudioDecoderFactory: AudioDecoderFactory {
    let id: String
    let factory: ModuleObject<FlowAudioDecoderFactory>

    init(info: ComponentInfo, factory: ModuleObject<FlowAudioDecoderFactory>) throws(NativeModuleError) {
        guard factory.vtable.support != nil else { throw .missingFunction("FlowAudioDecoderFactory.support") }
        guard factory.vtable.make != nil else { throw .missingFunction("FlowAudioDecoderFactory.make") }
        id = info.id
        self.factory = factory
    }

    func support(for format: AudioFormat) -> DecoderSupport {
        let vtable = factory.vtable
        let (code, message) = withFlowAudioFormat(format) { flow in
            withModuleError { vtable.support?(vtable.ctx, flow, $0) ?? FLOW_SUPPORT_NONE }
        }
        return DecoderSupport(code, reason: message)
    }

    func make(_ format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws -> any AudioDecoder {
        let vtable = factory.vtable
        let bridge = PCMSinkBridge(sink)
        var decoder = FlowAudioDecoder.empty()
        let (code, message) = withFlowAudioFormat(format) { flow in
            withFlowPCMFormat(output) { output in
                var configuration = FlowAudioDecoderConfiguration.empty()
                configuration.format = flow
                configuration.output = output
                return withModuleError { vtable.make?(vtable.ctx, &configuration, bridge.vtable, &decoder, $0) ?? FLOW_ERROR_FAILED }
            }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        return try NativeAudioDecoder(decoder, sink: bridge, factory: factory)
    }

    func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        guard let passthrough = factory.vtable.passthrough_format else { return nil }
        let ctx = factory.vtable.ctx
        var output = FlowPCMFormat.empty()
        let packs = withFlowAudioFormat(format) { passthrough(ctx, $0, &output) }
        return packs != 0 ? PCMFormat(output) : nil
    }
}

/// The module's FlowAudioDecoder as an AudioDecoder.
final class NativeAudioDecoder: AudioDecoder {
    private let vtable: FlowAudioDecoder
    // Valid until the decoder is destroyed, by the ABI.
    private let sink: PCMSinkBridge
    private let factory: ModuleObject<FlowAudioDecoderFactory>

    init(_ vtable: FlowAudioDecoder, sink: PCMSinkBridge, factory: ModuleObject<FlowAudioDecoderFactory>) throws(NativeModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let missing = [("decode", vtable.decode == nil), ("drain", vtable.drain == nil), ("flush", vtable.flush == nil)]
            .first { $0.1 }
        if let missing {
            vtable.destroy?(vtable.ctx)
            throw .missingFunction("FlowAudioDecoder.\(missing.0)")
        }
        self.vtable = vtable
        self.sink = sink
        self.factory = factory
    }

    deinit {
        vtable.destroy?(vtable.ctx)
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
    private static func failure(_ code: Int32, _ message: String) -> NativeModuleError {
        .failed(code: code, message: message)
    }
}

/// A PCMSink as the FlowPCMSink a decoder writes to.
final class PCMSinkBridge {
    let sink: any PCMSink
    let vtable: UnsafeMutablePointer<FlowPCMSink>

    init(_ sink: any PCMSink) {
        self.sink = sink
        vtable = .allocate(capacity: 1)
        var flow = FlowPCMSink.empty()
        flow.write = { ctx, samples, count, pts in
            guard let ctx, let samples, count > 0 else { return }
            Unmanaged<PCMSinkBridge>.fromOpaque(ctx).takeUnretainedValue().sink
                .write(UnsafeBufferPointer(start: samples, count: Int(clamping: count)), pts: pts.mediaTime)
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }
}
