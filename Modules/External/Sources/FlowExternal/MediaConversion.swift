import FlowMedia
import FlowModuleABI
import FlowModuleAPI
import Foundation

// Media descriptions between FlowMedia's types and flow_module.h's structs. Values outside the ABI read as unknown,
// never trap.

extension ColorInfo {
    // Indexed by code point: every frame carries its color, and the `h273:` initializers search all cases.
    private static let primaries = (0...255).map { ColorPrimaries(h273: $0) }
    private static let transfers = (0...255).map { TransferCharacteristics(h273: $0) }
    private static let matrices = (0...255).map { MatrixCoefficients(h273: $0) }
    private static let chromaLocations = (0...255).map { (code: Int) in
        ChromaLocation(h273: code == Int(FLOW_CHROMA_LOCATION_UNSPECIFIED) ? nil : code)
    }

    init(primaries: UInt8, transfer: UInt8, matrix: UInt8, range: UInt8, chromaLocation: UInt8) {
        self.init(
            primaries: Self.primaries[Int(primaries)],
            transfer: Self.transfers[Int(transfer)],
            matrix: Self.matrices[Int(matrix)],
            range: Int32(range) == FLOW_COLOR_RANGE_FULL ? .full : .limited,
            chromaLocation: Self.chromaLocations[Int(chromaLocation)]
        )
    }

    var abiRange: UInt8 { UInt8(range == .full ? FLOW_COLOR_RANGE_FULL : FLOW_COLOR_RANGE_LIMITED) }
    var abiChromaLocation: UInt8 { UInt8(chromaLocation.h273 ?? Int(FLOW_CHROMA_LOCATION_UNSPECIFIED)) }
}

extension FrameGeometry {
    init(rotation: Int32, mirrored: UInt8, pixelAspectNumerator: Int32, pixelAspectDenominator: Int32) {
        self.init(
            rotation: Rotation(degrees: Int(rotation)) ?? .none,
            mirrored: mirrored != 0,
            pixelAspectRatio: pixelAspectNumerator > 0 && pixelAspectDenominator > 0
                ? PixelAspectRatio(pixelAspectNumerator, pixelAspectDenominator) : .square
        )
    }
}

extension HDRMetadata {
    init(_ hdr: FlowHDRMetadata) {
        let primaries = withUnsafeBytes(of: hdr.display_primaries) { Array($0.bindMemory(to: Double.self)) }
        let low = hdr.display_luminance_min, high = hdr.display_luminance_max
        self.init(
            displayPrimaries: primaries.allSatisfy { $0 == 0 } ? [] : stride(from: 0, to: 8, by: 2).map { SIMD2(primaries[$0], primaries[$0 + 1]) },
            displayLuminance: (low == 0 && high == 0) || !(low <= high) ? nil : low...high,
            maxCLL: Int(max(hdr.max_cll, 0)),
            maxFALL: Int(max(hdr.max_fall, 0))
        )
    }
}

extension FlowHDRMetadata {
    init(_ hdr: HDRMetadata) {
        self = .empty()
        max_cll = Int32(clamping: hdr.maxCLL)
        max_fall = Int32(clamping: hdr.maxFALL)
        if hdr.displayPrimaries.count == 4 {
            let values = hdr.displayPrimaries.flatMap { [$0.x, $0.y] }
            withUnsafeMutableBytes(of: &display_primaries) { bytes in
                for (index, value) in values.enumerated() {
                    bytes.storeBytes(of: value, toByteOffset: index * MemoryLayout<Double>.stride, as: Double.self)
                }
            }
        }
        display_luminance_min = hdr.displayLuminance?.lowerBound ?? 0
        display_luminance_max = hdr.displayLuminance?.upperBound ?? 0
    }
}

private func bytes(_ pointer: UnsafePointer<UInt8>?, _ count: UInt64) -> [UInt8] {
    guard let pointer, count > 0 else { return [] }
    return Array(UnsafeBufferPointer(start: pointer, count: Int(clamping: count)))
}

// MARK: Formats from the module

extension VideoFormat {
    init(_ format: FlowVideoFormat) {
        let chroma: ChromaFormat? = switch Int32(format.chroma_format) {
        case FLOW_CHROMA_MONOCHROME: .monochrome
        case FLOW_CHROMA_SUBSAMPLED:
            .subsampled(log2Horizontal: Int(format.chroma_log2_horizontal), log2Vertical: Int(format.chroma_log2_vertical))
        default: nil
        }
        let rate = format.frame_rate_numerator > 0 && format.frame_rate_denominator > 0
        self.init(
            codec: CodecID(format.codec.string),
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            profile: format.profile >= 0 ? Int(format.profile) : nil,
            level: format.level >= 0 ? Int(format.level) : nil,
            bitDepth: Int(format.bit_depth),
            chromaFormat: chroma,
            chromaBitDepth: format.chroma_bit_depth > 0 ? Int(format.chroma_bit_depth) : nil,
            size: PixelSize(width: Int(format.width), height: Int(format.height)),
            color: ColorInfo(
                primaries: format.color_primaries, transfer: format.color_transfer, matrix: format.color_matrix,
                range: format.color_range, chromaLocation: format.chroma_location
            ),
            hdr: format.hdr.map { HDRMetadata(FlowHDRMetadata(reading: $0)) },
            geometry: FrameGeometry(
                rotation: format.rotation, mirrored: format.mirrored,
                pixelAspectNumerator: format.pixel_aspect_numerator, pixelAspectDenominator: format.pixel_aspect_denominator
            ),
            frameRate: rate ? FrameRate(format.frame_rate_numerator, format.frame_rate_denominator) : nil,
            reorderDepth: format.reorder_depth >= 0 ? Int(format.reorder_depth) : nil,
            extradata: bytes(format.extradata, format.extradata_size)
        )
    }
}

extension AudioFormat {
    init(_ format: FlowAudioFormat) {
        let count = Int(max(format.channel_count, 0))
        self.init(
            codec: CodecID(format.codec.string),
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            sampleRate: Int(format.sample_rate),
            channelLayout: format.channel_mask != 0 && format.channel_mask.nonzeroBitCount == count
                ? .positions(ChannelPositions(rawValue: format.channel_mask)) : .unknown(count: count),
            blockAlign: format.block_align > 0 ? Int(format.block_align) : nil,
            extradata: bytes(format.extradata, format.extradata_size)
        )
    }
}

extension SubtitleFormat {
    init(_ format: FlowSubtitleFormat) {
        self.init(
            codec: CodecID(format.codec.string),
            codecTag: format.codec_tag == 0 ? nil : format.codec_tag,
            extradata: bytes(format.extradata, format.extradata_size),
            size: format.width > 0 && format.height > 0 ? PixelSize(width: Int(format.width), height: Int(format.height)) : nil
        )
    }
}

extension PCMFormat {
    /// `nil` without a positive rate and channel count.
    init?(_ format: FlowPCMFormat) {
        guard format.sample_rate > 0, format.channel_count > 0 else { return nil }
        self.init(
            sampleRate: Int(format.sample_rate),
            channelCount: Int(format.channel_count),
            passthrough: format.passthrough.optionalString.map(CodecID.init(rawValue:))
        )
    }
}

extension Track {
    /// `nil` for a track whose kind lacks its format.
    init?(_ track: FlowTrack) {
        let format: Format
        switch Int32(track.kind) {
        case FLOW_TRACK_VIDEO:
            guard let video = track.video else { return nil }
            format = .video(VideoFormat(FlowVideoFormat(reading: video)))
        case FLOW_TRACK_AUDIO:
            guard let audio = track.audio else { return nil }
            format = .audio(AudioFormat(FlowAudioFormat(reading: audio)))
        case FLOW_TRACK_SUBTITLE:
            guard let subtitle = track.subtitle else { return nil }
            format = .subtitle(SubtitleFormat(FlowSubtitleFormat(reading: subtitle)))
        default:
            format = .other
        }
        self.init(
            index: Int(track.index),
            format: format,
            duration: track.duration.mediaTime,
            isDefault: track.is_default != 0,
            language: track.language.optionalString,
            title: track.title.optionalString
        )
    }
}

extension Attachment {
    init(_ attachment: FlowAttachment) {
        self.init(
            name: attachment.name.string,
            mimeType: attachment.mime_type.optionalString,
            data: Data(bytes(attachment.data, attachment.data_size))
        )
    }
}

// MARK: Formats to the module

/// `format` as FlowVideoFormat for the length of `body`.
func withFlowVideoFormat<Result>(_ format: VideoFormat, _ body: (UnsafePointer<FlowVideoFormat>) throws -> Result) rethrows -> Result {
    let hdr = format.hdr.map(FlowHDRMetadata.init)
    return try withFlowStr(format.codec.rawValue) { codec in
        try format.extradata.withUnsafeBufferPointer { extradata in
            try withUnsafePointer(to: hdr ?? .empty()) { hdrPointer in
                var flow = FlowVideoFormat.empty()
                flow.codec_tag = format.codecTag ?? 0
                flow.codec = codec
                flow.profile = Int32(clamping: format.profile ?? -1)
                flow.level = Int32(clamping: format.level ?? -1)
                flow.bit_depth = Int32(clamping: format.bitDepth)
                flow.chroma_bit_depth = Int32(clamping: format.chromaBitDepth ?? 0)
                flow.width = Int32(clamping: format.size.width)
                flow.height = Int32(clamping: format.size.height)
                flow.rotation = Int32(format.geometry.rotation.degrees)
                flow.mirrored = format.geometry.mirrored ? 1 : 0
                flow.pixel_aspect_numerator = format.geometry.pixelAspectRatio.numerator
                flow.pixel_aspect_denominator = format.geometry.pixelAspectRatio.denominator
                flow.frame_rate_numerator = format.frameRate?.numerator ?? 0
                flow.frame_rate_denominator = format.frameRate?.denominator ?? 0
                flow.reorder_depth = Int32(clamping: format.reorderDepth ?? -1)
                switch format.chromaFormat {
                case nil:
                    flow.chroma_format = UInt8(FLOW_CHROMA_UNKNOWN)
                case .monochrome:
                    flow.chroma_format = UInt8(FLOW_CHROMA_MONOCHROME)
                case .subsampled(let horizontal, let vertical):
                    flow.chroma_format = UInt8(FLOW_CHROMA_SUBSAMPLED)
                    flow.chroma_log2_horizontal = UInt8(clamping: horizontal)
                    flow.chroma_log2_vertical = UInt8(clamping: vertical)
                }
                flow.color_primaries = UInt8(clamping: format.color.primaries.h273)
                flow.color_transfer = UInt8(clamping: format.color.transfer.h273)
                flow.color_matrix = UInt8(clamping: format.color.matrix.h273)
                flow.color_range = format.color.abiRange
                flow.chroma_location = format.color.abiChromaLocation
                flow.hdr = hdr == nil ? nil : hdrPointer
                flow.extradata = extradata.baseAddress
                flow.extradata_size = UInt64(extradata.count)
                return try body(&flow)
            }
        }
    }
}

/// `format` as FlowAudioFormat for the length of `body`.
func withFlowAudioFormat<Result>(_ format: AudioFormat, _ body: (UnsafePointer<FlowAudioFormat>) throws -> Result) rethrows -> Result {
    try withFlowStr(format.codec.rawValue) { codec in
        try format.extradata.withUnsafeBufferPointer { extradata in
            var flow = FlowAudioFormat.empty()
            flow.codec_tag = format.codecTag ?? 0
            flow.codec = codec
            flow.sample_rate = Int32(clamping: format.sampleRate)
            flow.channel_count = Int32(clamping: format.channelCount)
            if case .positions(let positions) = format.channelLayout { flow.channel_mask = positions.rawValue }
            flow.block_align = Int32(clamping: format.blockAlign ?? 0)
            flow.extradata = extradata.baseAddress
            flow.extradata_size = UInt64(extradata.count)
            return try body(&flow)
        }
    }
}

/// `format` as FlowSubtitleFormat for the length of `body`.
func withFlowSubtitleFormat<Result>(_ format: SubtitleFormat, _ body: (UnsafePointer<FlowSubtitleFormat>) throws -> Result) rethrows -> Result {
    try withFlowStr(format.codec.rawValue) { codec in
        try format.extradata.withUnsafeBufferPointer { extradata in
            var flow = FlowSubtitleFormat.empty()
            flow.codec_tag = format.codecTag ?? 0
            flow.codec = codec
            flow.width = Int32(clamping: format.size?.width ?? 0)
            flow.height = Int32(clamping: format.size?.height ?? 0)
            flow.extradata = extradata.baseAddress
            flow.extradata_size = UInt64(extradata.count)
            return try body(&flow)
        }
    }
}

/// `format` as FlowPCMFormat for the length of `body`.
func withFlowPCMFormat<Result>(_ format: PCMFormat, _ body: (UnsafePointer<FlowPCMFormat>) throws -> Result) rethrows -> Result {
    try withFlowStr(format.passthrough?.rawValue ?? "") { passthrough in
        var flow = FlowPCMFormat.empty()
        flow.sample_rate = Int32(clamping: format.sampleRate)
        flow.channel_count = Int32(clamping: format.channelCount)
        flow.passthrough = passthrough
        return try body(&flow)
    }
}

// MARK: Packets

/// A Packet's owner when it has no bytes: nothing to keep alive.
private final class NoBytes: Sendable {
    static let owner = NoBytes()
}

extension Packet {
    /// A packet from `Demuxer.read_packet`, taking over its `owner` reference.
    init(taking packet: FlowPacket) throws(NativeModuleError) {
        let owner: any AnyObject & Sendable
        if let reference = packet.owner {
            // Every FlowRef is a Sendable object Flow made (`ref_make`) or owns (`Packet.owner`); the existentials share
            // a layout, as Sendable adds no witness table.
            owner = unsafeBitCast(
                Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).takeRetainedValue(), to: (any AnyObject & Sendable).self
            )
        } else if packet.byte_count == 0 {
            owner = NoBytes.owner
        } else {
            throw .invalid("a packet with bytes but no owner")
        }
        self.init(
            trackIndex: Int(packet.track_index),
            pts: packet.pts.mediaTime,
            dts: packet.dts.mediaTime,
            duration: packet.duration.mediaTime,
            isKeyframe: packet.is_keyframe != 0,
            isDiscardable: packet.is_discardable != 0,
            bytes: UnsafeRawBufferPointer(start: packet.bytes, count: packet.bytes == nil ? 0 : Int(clamping: packet.byte_count)),
            owner: owner,
            trim: SampleTrim(start: max(packet.trim_start, 0), end: max(packet.trim_end, 0)),
            padding: max(packet.padding, 0)
        )
    }
}

extension FlowPacket {
    /// `packet` for a decoder, its owner borrowed: the decoder retains it to keep the bytes.
    @inline(__always)
    init(borrowing packet: Packet) {
        self = .empty()
        track_index = Int32(truncatingIfNeeded: packet.trackIndex)
        pts = FlowTime(packet.pts)
        dts = FlowTime(packet.dts)
        duration = FlowTime(packet.duration)
        bytes = packet.bytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
        byte_count = UInt64(packet.bytes.count)
        owner = OpaquePointer(Unmanaged.passUnretained(packet.owner as AnyObject).toOpaque())
        trim_start = packet.trim.start
        trim_end = packet.trim.end
        padding = packet.padding
        generation = packet.generation
        is_keyframe = packet.isKeyframe ? 1 : 0
        is_discardable = packet.isDiscardable ? 1 : 0
    }
}
