import CoreVideo
public import FlowMedia
public import FlowModuleAPI
import Foundation
public import IOSurface
public import Synchronization

public struct MockSubtitleDecoderFactory: SubtitleDecoderFactory {
    public var id: String
    /// Throws from `decode` after this many packets.
    public var failsAfterPackets: Int?
    public let counters = Counters()
    /// `make` waits while it is closed, as a slow decoder setup would.
    public let gate = MakeGate()

    public final class Counters: Sendable {
        public let packets = Atomic<Int>(0)
        public let flushes = Atomic<Int>(0)
        /// Decoders made and not yet released.
        public let live = Atomic<Int>(0)
    }

    public init(id: String = "mock-subtitle-decoder", failsAfterPackets: Int? = nil) {
        self.id = id
        self.failsAfterPackets = failsAfterPackets
    }

    public func support(for format: SubtitleFormat) -> DecoderSupport { format.codec == .movText ? .software : .none(reason: "no \(format.codec) decoder") }

    public func make(_ format: SubtitleFormat) throws -> any SubtitleDecoder {
        gate.pass()
        return MockSubtitleDecoder(counters: counters, failsAfterPackets: failsAfterPackets)
    }
}

/// Holds callers of `pass()` while closed; open by default.
public final class MakeGate: Sendable {
    private let closed = Atomic<Bool>(false)

    public init() {}

    public func close() {
        closed.store(true, ordering: .releasing)
    }

    public func open() {
        closed.store(false, ordering: .releasing)
    }

    func pass() {
        while closed.load(ordering: .acquiring) {
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}

/// One ASS event per packet; the packet bytes are the text.
final class MockSubtitleDecoder: SubtitleDecoder {
    private let counters: MockSubtitleDecoderFactory.Counters
    private let failsAfterPackets: Int?
    private var count = 0

    init(counters: MockSubtitleDecoderFactory.Counters, failsAfterPackets: Int?) {
        self.counters = counters
        self.failsAfterPackets = failsAfterPackets
        counters.live.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        counters.live.wrappingSubtract(1, ordering: .relaxed)
    }

    var kind: SubtitleKind { .ass }
    var assHeader: String? { "[Script Info]\nScriptType: v4.00+\n" }

    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws {
        count += 1
        if let failsAfterPackets, count > failsAfterPackets { throw MockError(description: "corrupt subtitle") }
        counters.packets.wrappingAdd(1, ordering: .relaxed)
        let text = String(decoding: packet.bytes, as: UTF8.self)
        events.append(.ass(ASSEvent(pts: packet.pts ?? .zero, duration: packet.duration, line: "0,0,Default,,0,0,0,,\(text)")))
    }

    func flush() {
        counters.flushes.wrappingAdd(1, ordering: .relaxed)
    }
}

/// What mock subtitle renderers saw; read from tests.
public final class SubtitleLog: Sendable {
    /// Text of every event added, in order.
    public let added = Mutex<[String]>([])
    public let flushes = Atomic<Int>(0)
    public let renders = Atomic<Int>(0)
    /// The style of the last render.
    public let style = Mutex<SubtitleStyle?>(nil)
    /// Renderers made and not yet released.
    public let live = Atomic<Int>(0)
    /// File names of the attachments the last renderer was made with.
    public let attachments = Mutex<[String]>([])
    /// Text drawn into each overlay image, by IOSurface.
    private let texts = Mutex<[IOSurfaceID: String]>([:])

    /// The text of an overlay image a mock renderer drew.
    public func text(of surface: IOSurfaceID?) -> String? {
        guard let surface else { return nil }
        return texts.withLock { $0[surface] }
    }

    func record(_ text: String, surface: IOSurfaceID) {
        texts.withLock { $0[surface] = text }
    }
}

public struct MockSubtitleRendererFactory: SubtitleRendererFactory {
    public var id: String
    public var failsToMake: Bool
    public let log = SubtitleLog()

    public init(id: String = "mock-subtitle-renderer", failsToMake: Bool = false) {
        self.id = id
        self.failsToMake = failsToMake
    }

    public func support(for kind: SubtitleKind) -> Bool { kind == .ass }

    public func make(assHeader: String?, attachments: [Attachment]) throws -> any SubtitleRenderer {
        if failsToMake { throw MockError(description: "\(id) cannot draw") }
        log.attachments.withLock { $0 = attachments.map(\.name) }
        return MockSubtitleRenderer(log: log)
    }
}

/// Draws the texts of the events showing, joined by newlines, into a 16×16 IOSurface; the same frame while unchanged.
final class MockSubtitleRenderer: SubtitleRenderer {
    private let log: SubtitleLog
    private var events: [ASSEvent] = []
    /// Every image drawn, kept so IOSurface IDs in the log stay unique.
    private var images: [CVPixelBuffer] = []
    private var last: (key: Drawn, frame: OverlayFrame)?

    private struct Drawn: Equatable {
        var text: String
        var style: SubtitleStyle
        var target: OverlayTarget
    }

    init(log: SubtitleLog) {
        self.log = log
        log.live.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        log.live.wrappingSubtract(1, ordering: .relaxed)
    }

    func add(_ event: SubtitleEvent) {
        guard case .ass(let event) = event else { return }
        events.append(event)
        let text = event.line.split(separator: ",", maxSplits: 8).last.map(String.init) ?? ""
        log.added.withLock { $0.append(text) }
    }

    func flush() {
        events.removeAll()
        last = nil
        log.flushes.wrappingAdd(1, ordering: .relaxed)
    }

    func render(at time: MediaTime, target: OverlayTarget, style: SubtitleStyle) -> OverlayFrame? {
        log.renders.wrappingAdd(1, ordering: .relaxed)
        log.style.withLock { $0 = style }
        let text = events
            .filter { event in event.pts <= time && (event.duration.map { time < event.pts + $0 } ?? true) }
            .map { $0.line.split(separator: ",", maxSplits: 8).last.map(String.init) ?? "" }
            .joined(separator: "\n")
        guard !text.isEmpty else {
            last = nil
            return nil
        }
        let key = Drawn(text: text, style: style, target: target)
        if let last, last.key == key { return last.frame }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        log.record(text, surface: IOSurfaceGetID(surface))
        images.append(buffer)
        let frame = OverlayFrame(image: buffer, rect: PixelRect(x: 0, y: 0, width: 16, height: 16), target: target)
        last = (key, frame)
        return frame
    }
}
