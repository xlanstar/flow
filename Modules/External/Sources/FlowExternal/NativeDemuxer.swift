import FlowMedia
import FlowModuleABI
import FlowModuleAPI

/// The module's FlowDemuxerFactory as a DemuxerFactory.
struct NativeDemuxerFactory: DemuxerFactory {
    let id: String
    let factory: ModuleObject<FlowDemuxerFactory>

    init(info: ComponentInfo, factory: ModuleObject<FlowDemuxerFactory>) throws(NativeModuleError) {
        guard factory.vtable.probe != nil else { throw .missingFunction("FlowDemuxerFactory.probe") }
        guard factory.vtable.make != nil else { throw .missingFunction("FlowDemuxerFactory.make") }
        id = info.id
        self.factory = factory
    }

    func probe(_ source: any MediaSource) -> ProbeScore {
        let bridge = MediaSourceBridge(source)
        let score = factory.vtable.probe?(factory.vtable.ctx, bridge.vtable) ?? FLOW_PROBE_UNSUPPORTED
        return ProbeScore(rawValue: Int(max(score, FLOW_PROBE_UNSUPPORTED)))
    }

    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        let vtable = factory.vtable
        let sourceBridge = MediaSourceBridge(source)
        let openerBridge = MediaOpenerBridge(opener)
        var demuxer = FlowDemuxer.empty()
        let (code, message) = withModuleError {
            vtable.make?(vtable.ctx, sourceBridge.vtable, openerBridge.vtable, &demuxer, $0) ?? FLOW_ERROR_FAILED
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        return try NativeDemuxer(demuxer, factory: factory, source: sourceBridge, opener: openerBridge)
    }
}

/// The module's FlowDemuxer as a Demuxer. Tracks and attachments are copied once, as they are stable.
final class NativeDemuxer: Demuxer {
    let tracks: [Track]
    let attachments: [Attachment]
    private let vtable: FlowDemuxer
    // Valid until the demuxer is destroyed, by the ABI.
    private let factory: ModuleObject<FlowDemuxerFactory>
    private let source: MediaSourceBridge
    private let opener: MediaOpenerBridge

    init(
        _ vtable: FlowDemuxer,
        factory: ModuleObject<FlowDemuxerFactory>,
        source: MediaSourceBridge,
        opener: MediaOpenerBridge
    ) throws(NativeModuleError) {
        self.vtable = vtable
        self.factory = factory
        self.source = source
        self.opener = opener
        let required: [(String, Bool)] = [
            ("track_count", vtable.track_count != nil), ("track", vtable.track != nil),
            ("set_enabled_tracks", vtable.set_enabled_tracks != nil), ("read_packet", vtable.read_packet != nil),
            ("seek", vtable.seek != nil),
        ]
        var tracks: [Track] = []
        var attachments: [Attachment] = []
        if let missing = required.first(where: { !$0.1 }) {
            vtable.destroy?(vtable.ctx)
            throw .missingFunction("FlowDemuxer.\(missing.0)")
        }
        for index in 0..<(vtable.track_count?(vtable.ctx) ?? 0) {
            var track = FlowTrack.empty()
            vtable.track?(vtable.ctx, index, &track)
            guard let converted = Track(track) else {
                vtable.destroy?(vtable.ctx)
                throw .invalid("track \(index) lacks the format of its kind")
            }
            tracks.append(converted)
        }
        if let count = vtable.attachment_count, let read = vtable.attachment {
            for index in 0..<count(vtable.ctx) {
                var attachment = FlowAttachment.empty()
                read(vtable.ctx, index, &attachment)
                attachments.append(Attachment(attachment))
            }
        }
        self.tracks = tracks
        self.attachments = attachments
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    func setEnabledTracks(_ indices: Set<Int>) {
        let list = indices.map { Int32(truncatingIfNeeded: $0) }
        list.withUnsafeBufferPointer { vtable.set_enabled_tracks?(vtable.ctx, $0.baseAddress, UInt32($0.count)) }
    }

    func readPacket() throws -> Packet? {
        let vtable = vtable
        var packet = FlowPacket.empty()
        let (code, message) = withModuleError { vtable.read_packet?(vtable.ctx, &packet, $0) ?? FLOW_ERROR_FAILED }
        switch code {
        case FLOW_OK: return try Packet(taking: packet)
        case FLOW_END_OF_STREAM: return nil
        default: throw NativeModuleError.failed(code: code, message: message)
        }
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        let vtable = vtable
        let flowMode = switch mode {
        case .keyframe: FLOW_SEEK_KEYFRAME
        case .exact: FLOW_SEEK_EXACT
        }
        let (code, message) = withModuleError { vtable.seek?(vtable.ctx, FlowTime(time), flowMode, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
    }

    func cancel() {
        vtable.cancel?(vtable.ctx)
    }
}
