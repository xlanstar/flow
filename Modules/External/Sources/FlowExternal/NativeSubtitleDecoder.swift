import FlowMedia
import FlowModuleABI
import FlowModuleAPI

/// The module's FlowSubtitleDecoderFactory as a SubtitleDecoderFactory.
struct NativeSubtitleDecoderFactory: SubtitleDecoderFactory {
    let id: String
    let factory: ModuleObject<FlowSubtitleDecoderFactory>

    init(info: ComponentInfo, factory: ModuleObject<FlowSubtitleDecoderFactory>) throws(NativeModuleError) {
        guard factory.vtable.support != nil else { throw .missingFunction("FlowSubtitleDecoderFactory.support") }
        guard factory.vtable.make != nil else { throw .missingFunction("FlowSubtitleDecoderFactory.make") }
        id = info.id
        self.factory = factory
    }

    func support(for format: SubtitleFormat) -> DecoderSupport {
        let vtable = factory.vtable
        let (code, message) = withFlowSubtitleFormat(format) { flow in
            withModuleError { vtable.support?(vtable.ctx, flow, $0) ?? FLOW_SUPPORT_NONE }
        }
        return DecoderSupport(code, reason: message)
    }

    func make(_ format: SubtitleFormat) throws -> any SubtitleDecoder {
        let vtable = factory.vtable
        var decoder = FlowSubtitleDecoder.empty()
        let (code, message) = withFlowSubtitleFormat(format) { flow in
            withModuleError { vtable.make?(vtable.ctx, flow, &decoder, $0) ?? FLOW_ERROR_FAILED }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        return try NativeSubtitleDecoder(decoder, factory: factory)
    }
}

/// The module's FlowSubtitleDecoder as a SubtitleDecoder: events are copied into `SubtitleEvent`s.
final class NativeSubtitleDecoder: SubtitleDecoder {
    let kind: SubtitleKind
    let assHeader: String?
    private let vtable: FlowSubtitleDecoder
    // Valid until the decoder is destroyed, by the ABI.
    private let factory: ModuleObject<FlowSubtitleDecoderFactory>

    init(_ vtable: FlowSubtitleDecoder, factory: ModuleObject<FlowSubtitleDecoderFactory>) throws(NativeModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let kind: SubtitleKind? = switch vtable.kind?(vtable.ctx) {
        case FLOW_SUBTITLE_ASS: .ass
        case FLOW_SUBTITLE_BITMAP: .bitmap
        default: nil
        }
        let failure: NativeModuleError? = if vtable.decode == nil {
            .missingFunction("FlowSubtitleDecoder.decode")
        } else if vtable.flush == nil {
            .missingFunction("FlowSubtitleDecoder.flush")
        } else if kind == nil {
            .invalid("subtitle kind is neither ASS nor bitmap")
        } else {
            nil
        }
        if let failure {
            vtable.destroy?(vtable.ctx)
            throw failure
        }
        // swiftlint:disable:next force_unwrapping - Checked above.
        self.kind = kind!
        assHeader = kind == .ass ? vtable.ass_header?(vtable.ctx).optionalString : nil
        self.vtable = vtable
        self.factory = factory
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws {
        let vtable = vtable
        var flow = FlowPacket(borrowing: packet)
        let (code, message) = withUnsafeMutablePointer(to: &events) { events in
            var sink = FlowSubtitleEventSink.empty()
            sink.ctx = UnsafeMutableRawPointer(events)
            sink.add_ass = { ctx, event in
                guard let ctx, let event else { return }
                let ass = FlowASSEvent(reading: event)
                guard let pts = ass.pts.mediaTime else { return }
                ctx.assumingMemoryBound(to: [SubtitleEvent].self).pointee
                    .append(.ass(ASSEvent(pts: pts, duration: ass.duration.mediaTime, line: ass.line.string)))
            }
            sink.add_bitmap = { ctx, event in
                guard let ctx, let event, let bitmap = BitmapEvent(FlowBitmapEvent(reading: event)) else { return }
                ctx.assumingMemoryBound(to: [SubtitleEvent].self).pointee.append(.bitmap(bitmap))
            }
            return withModuleError { vtable.decode?(vtable.ctx, &flow, &sink, $0) ?? FLOW_ERROR_FAILED }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
    }

    func flush() {
        vtable.flush?(vtable.ctx)
    }
}

extension BitmapEvent {
    /// `nil` without a time; rects without pixels are left out.
    init?(_ event: FlowBitmapEvent) {
        guard let pts = event.pts.mediaTime else { return nil }
        var rects: [BitmapRect] = []
        if let list = event.rects {
            for index in 0..<Int(event.rect_count) {
                guard let pointer = list[index] else { continue }
                let rect = FlowBitmapRect(reading: pointer)
                guard let pixels = rect.pixels, rect.width > 0, rect.height > 0, Int(rect.stride) >= Int(rect.width) * 4 else { continue }
                rects.append(BitmapRect(
                    frame: PixelRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height)),
                    stride: Int(rect.stride),
                    pixels: Array(UnsafeBufferPointer(start: pixels, count: Int(rect.stride) * Int(rect.height)))
                ))
            }
        }
        self.init(
            pts: pts,
            duration: event.duration.mediaTime,
            canvasSize: PixelSize(width: Int(max(event.canvas_width, 0)), height: Int(max(event.canvas_height, 0))),
            rects: rects
        )
    }
}
