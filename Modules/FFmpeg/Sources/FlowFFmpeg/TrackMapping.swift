import FlowMedia
import FlowModuleAPI
import Foundation
import libavcodec
import libavformat
import libavutil

/// `AVStream` → `Track`; container values first, then the codec configuration record.
enum TrackMapping {
    /// - Parameter record: H.264 / HEVC's avcC / hvcC made from parameter sets in the packets, for containers whose
    ///   header has none (MPEG-TS).
    static func track(
        _ stream: UnsafeMutablePointer<AVStream>,
        container: UnsafeMutablePointer<AVFormatContext>,
        record: [UInt8]? = nil
    ) -> Track {
        let parameters = stream.pointee.codecpar.pointee
        let index = Int(stream.pointee.index)
        let codec = CodecID(parameters.codec_id)
        let codecTag = parameters.codec_tag != 0 ? parameters.codec_tag : nil
        let format: Track.Format = switch parameters.codec_type {
        case AVMEDIA_TYPE_VIDEO where stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0:
            .video(videoFormat(stream, codec: codec, codecTag: codecTag, record: record))
        case AVMEDIA_TYPE_AUDIO:
            .audio(AudioFormat(
                codec: codec,
                codecTag: codecTag,
                sampleRate: Int(parameters.sample_rate),
                channelLayout: ChannelLayout(parameters.ch_layout),
                blockAlign: parameters.block_align > 0 ? Int(parameters.block_align) : nil,
                extradata: extradata(parameters)
            ))
        case AVMEDIA_TYPE_SUBTITLE:
            .subtitle(SubtitleFormat(
                codec: codec,
                codecTag: codecTag,
                extradata: extradata(parameters),
                size: parameters.width > 0 && parameters.height > 0
                    ? PixelSize(width: Int(parameters.width), height: Int(parameters.height)) : nil
            ))
        default:
            .other
        }
        var duration = LibAV.time(stream.pointee.duration, stream.pointee.time_base)
        if duration == nil, container.pointee.duration != LibAV.noPTS {
            duration = LibAV.time(container.pointee.duration, AVRational(num: 1, den: AV_TIME_BASE))
        }
        func tag(_ key: String) -> String? {
            av_dict_get(stream.pointee.metadata, key, nil, 0).map { String(cString: $0.pointee.value) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let language = tag("language").flatMap { $0 == "und" ? nil : $0 }
        return Track(
            index: index,
            format: format,
            duration: duration,
            isDefault: stream.pointee.disposition & AV_DISPOSITION_DEFAULT != 0,
            language: language,
            // MP4 keeps the title in the track's `name` box, which libavformat reports under that key.
            title: tag("title") ?? tag("name")
        )
    }

    /// An attachment stream's file (Matroska fonts); `nil` for other streams.
    static func attachment(_ stream: UnsafeMutablePointer<AVStream>) -> Attachment? {
        let parameters = stream.pointee.codecpar.pointee
        guard parameters.codec_type == AVMEDIA_TYPE_ATTACHMENT, let data = parameters.extradata, parameters.extradata_size > 0
        else { return nil }
        func tag(_ key: String) -> String? {
            av_dict_get(stream.pointee.metadata, key, nil, 0).map { String(cString: $0.pointee.value) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return Attachment(
            name: tag("filename") ?? "attachment \(stream.pointee.index)",
            mimeType: tag("mimetype"),
            data: Data(bytes: data, count: Int(parameters.extradata_size))
        )
    }

    private static func extradata(_ parameters: AVCodecParameters) -> [UInt8] {
        guard let data = parameters.extradata, parameters.extradata_size > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(parameters.extradata_size)))
    }

    private static func videoFormat(_ stream: UnsafeMutablePointer<AVStream>, codec: CodecID, codecTag: UInt32?, record: [UInt8]?) -> VideoFormat {
        let parameters = stream.pointee.codecpar.pointee
        let extradata = record ?? configurationRecord(codec, extradata(parameters))
        let sets = ParameterSets(codec: codec, extradata: extradata)
        let size = PixelSize(width: Int(parameters.width), height: Int(parameters.height))

        var format = VideoFormat(
            codec: codec,
            codecTag: codecTag,
            profile: profile(parameters.profile, codec: codec) ?? sets?.profile,
            level: parameters.level != AV_PROFILE_UNKNOWN ? Int(parameters.level) : sets?.level,
            bitDepth: sets?.bitDepth ?? 8,
            chromaFormat: sets?.chromaFormat,
            chromaBitDepth: sets?.chromaBitDepth,
            size: size.isEmpty ? sets?.size ?? size : size,
            color: color(parameters, fallback: sets),
            hdr: hdr(parameters, fallback: sets?.hdr),
            geometry: geometry(stream, fallback: sets?.pixelAspectRatio),
            frameRate: frameRate(average: stream.pointee.avg_frame_rate, nominal: stream.pointee.r_frame_rate) ?? sets?.frameRate,
            fieldOrder: fieldOrder(parameters.field_order) ?? sets?.fieldOrder ?? codedFieldOrder(codec, extradata),
            reorderDepth: sets?.reorderDepth,
            extradata: extradata
        )
        if codec == .prores, let codecTag, let layout = proRes(codecTag) {
            (format.chromaFormat, format.bitDepth, format.chromaBitDepth) = (layout.chroma, layout.bitDepth, layout.bitDepth)
        }
        if format.chromaFormat == nil, let chroma = CodecSampling.chromaFormat(codec, profile: format.profile, extradata: extradata) {
            (format.chromaFormat, format.chromaBitDepth) = (chroma, 8)
        }
        if codec == .av1, let header = AV1Header(record: extradata) {
            format = av1(format, header: header, hasRange: parameters.color_range != AVCOL_RANGE_UNSPECIFIED)
        }
        if codec == .mpeg4, format.size.isEmpty, let size = MPEG4Header.size(extradata) { format.size = size }
        if codec == .mpeg2Video {
            format.color = MPEG2Header.color(extradata, filling: format.color)
            format.frameRate = MPEG2Header.frameRate(extradata) ?? format.frameRate
        }
        // Set when libavformat parsed the stream (other containers, or after probing).
        if parameters.format >= 0, let descriptor = av_pix_fmt_desc_get(AVPixelFormat(rawValue: parameters.format)) {
            format.bitDepth = Int(descriptor.pointee.comp.0.depth)
            (format.chromaFormat, format.chromaBitDepth) = chroma(descriptor.pointee)
        }
        // H.264 and HEVC code RGB as 4:4:4 with the identity matrix; RGB has no chroma format (as VP9's and AV1's headers say).
        if format.color.matrix == .identity, format.chromaFormat == .yuv444 { (format.chromaFormat, format.chromaBitDepth) = (nil, nil) }
        return CodecSampling.fillingChromaLocation(format)
    }

    /// H.264 and HEVC `extradata` as the avcC / hvcC record the contract carries (configurationVersion 1), as MP4 and
    /// Matroska's CodecPrivate store it; parameter sets in Annex B form (AVI, VfW-mode Matroska) make one. Empty for
    /// anything else, so decoders see none.
    static func configurationRecord(_ codec: CodecID, _ bytes: [UInt8]) -> [UInt8] {
        guard codec == .h264 || codec == .hevc, let version = bytes.first else { return bytes }
        if version == 1 { return bytes }
        let units = bytes.withUnsafeBytes { raw in AnnexBUnits(raw).map { bytes[$0.payload] } }
        return ParameterSets.record(codec: codec, units: units) ?? []
    }

    /// Whether `codec`'s packets are Annex B byte streams, which `AnnexBConverter` rewrites for the record: H.264 and
    /// HEVC whose container `extradata` is not an avcC / hvcC record (MPEG-TS, AVI, VfW-mode Matroska).
    static func isAnnexB(_ parameters: AVCodecParameters) -> Bool {
        let codec = CodecID(parameters.codec_id)
        guard codec == .h264 || codec == .hevc else { return false }
        guard let extradata = parameters.extradata, parameters.extradata_size > 0 else { return true }
        return extradata.pointee != 1
    }

    /// A VP9 track's format completed from its first keyframe's header, with the `vpcC` record VideoToolbox takes in
    /// `extradata` (docs/architecture/modules.md#ffmpeg). Color comes from the container first; the header gives the
    /// matrix and, where the container has none (`hasRange` false), the range.
    static func vp9(_ format: VideoFormat, header: VP9Header, hasRange: Bool) -> VideoFormat {
        var format = format
        format.profile = header.profile
        format.bitDepth = header.bitDepth
        format.chromaFormat = header.chromaFormat
        format.chromaBitDepth = header.chromaFormat == nil ? nil : header.bitDepth
        if format.size.isEmpty { format.size = header.size }
        if format.color.matrix == .unspecified { format.color.matrix = header.matrix }
        if !hasRange { format.color.range = header.range }
        format.level = format.level ?? VP9Header.level(size: format.size, frameRate: format.frameRate)
        format.extradata = VP9Header.configurationRecord(format) ?? []
        return format
    }

    /// An AV1 track's format completed from its av1C record or a keyframe's sequence header and HDR metadata
    /// (docs/architecture/modules.md#ffmpeg). The container's color and HDR metadata come first; the bitstream fills what
    /// the container leaves unspecified, and the range where the container has none (`hasRange` false).
    static func av1(_ format: VideoFormat, header: AV1Header, hasRange: Bool) -> VideoFormat {
        var format = format
        format.profile = header.profile
        format.level = header.level
        format.bitDepth = header.bitDepth
        format.chromaFormat = header.chromaFormat
        format.chromaBitDepth = header.chromaFormat == nil || header.chromaFormat == .monochrome ? nil : header.bitDepth
        if format.size.isEmpty, let size = header.size { format.size = size }
        let bitstream = header.color
        if format.color.primaries == .unspecified { format.color.primaries = bitstream.primaries }
        if format.color.transfer == .unspecified { format.color.transfer = bitstream.transfer }
        if format.color.matrix == .unspecified { format.color.matrix = bitstream.matrix }
        if format.color.chromaLocation == .unspecified { format.color.chromaLocation = bitstream.chromaLocation }
        if !hasRange, header.hasColor { format.color.range = bitstream.range }
        var hdr = format.hdr ?? HDRMetadata()
        if let inBand = header.hdr {
            if hdr.displayPrimaries.isEmpty { hdr.displayPrimaries = inBand.displayPrimaries }
            if hdr.displayLuminance == nil { hdr.displayLuminance = inBand.displayLuminance }
            if hdr.maxCLL == 0, hdr.maxFALL == 0 { (hdr.maxCLL, hdr.maxFALL) = (inBand.maxCLL, inBand.maxFALL) }
        }
        format.hdr = hdr.isEmpty ? nil : hdr
        return format
    }

    /// ProRes has no configuration record: the fourcc names the family, which fixes the sampling (Apple ProRes white
    /// paper). 4444 may add alpha, which only the frame header tells.
    static func proRes(_ codecTag: UInt32) -> (chroma: ChromaFormat, bitDepth: Int)? {
        // `MKTAG`: the first character in the low byte.
        switch String(decoding: (0..<4).map { UInt8(truncatingIfNeeded: codecTag >> (8 * $0)) }, as: UTF8.self) {
        case "apco", "apcs", "apcn", "apch": (.yuv422, 10)
        case "ap4h", "ap4x": (.yuv444, 12)
        default: nil
        }
    }

    /// The bitstream's profile: FFmpeg adds constraint flags above H.264's `profile_idc`.
    static func profile(_ value: Int32, codec: CodecID) -> Int? {
        guard value != AV_PROFILE_UNKNOWN else { return nil }
        return codec == .h264 ? Int(value) & 0xFF : Int(value)
    }

    /// `nil` format for pixel formats that are not Y'CbCr.
    static func chroma(_ descriptor: AVPixFmtDescriptor) -> (format: ChromaFormat?, bitDepth: Int?) {
        let notYCbCr = UInt64(AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_PAL | AV_PIX_FMT_FLAG_BAYER | AV_PIX_FMT_FLAG_XYZ | AV_PIX_FMT_FLAG_HWACCEL)
        guard descriptor.flags & notYCbCr == 0 else { return (nil, nil) }
        // Gray formats may add alpha as a second component.
        let hasAlpha = descriptor.flags & UInt64(AV_PIX_FMT_FLAG_ALPHA) != 0
        guard Int(descriptor.nb_components) - (hasAlpha ? 1 : 0) > 1 else { return (.monochrome, nil) }
        let format = ChromaFormat.subsampled(log2Horizontal: Int(descriptor.log2_chroma_w), log2Vertical: Int(descriptor.log2_chroma_h))
        return (format, Int(descriptor.comp.1.depth))
    }

    /// H.273 code points; FFmpeg's enums use the same values.
    private static func color(_ parameters: AVCodecParameters, fallback: ParameterSets?) -> ColorInfo {
        var color = ColorInfo(
            primaries: ColorPrimaries(h273: Int(parameters.color_primaries.rawValue)),
            transfer: TransferCharacteristics(h273: Int(parameters.color_trc.rawValue)),
            matrix: MatrixCoefficients(h273: Int(parameters.color_space.rawValue)),
            range: parameters.color_range == AVCOL_RANGE_JPEG ? .full : .limited,
            // AVChromaLocation is H.273 + 1, with 0 for unspecified.
            chromaLocation: ChromaLocation(h273: parameters.chroma_location.rawValue > 0 ? Int(parameters.chroma_location.rawValue) - 1 : nil)
        )
        guard let vui = fallback?.color else { return color }
        if color.primaries == .unspecified { color.primaries = vui.primaries }
        if color.transfer == .unspecified { color.transfer = vui.transfer }
        if color.matrix == .unspecified { color.matrix = vui.matrix }
        if color.chromaLocation == .unspecified { color.chromaLocation = vui.chromaLocation }
        if parameters.color_range == AVCOL_RANGE_UNSPECIFIED, fallback?.hasRange == true { color.range = vui.range }
        return color
    }

    /// Container boxes (mdcv / clli, Matroska `MasteringMetadata`) first, then SEI in the configuration record.
    private static func hdr(_ parameters: AVCodecParameters, fallback: HDRMetadata?) -> HDRMetadata? {
        var metadata = fallback ?? HDRMetadata()
        if let display = sideData(parameters, AV_PKT_DATA_MASTERING_DISPLAY_METADATA, as: AVMasteringDisplayMetadata.self) {
            func point(_ xy: (AVRational, AVRational)) -> SIMD2<Double> { SIMD2(av_q2d(xy.0), av_q2d(xy.1)) }
            if display.has_primaries != 0 {
                let rgb = display.display_primaries
                metadata.displayPrimaries = [point(rgb.0), point(rgb.1), point(rgb.2), point(display.white_point)]
            }
            if display.has_luminance != 0 {
                metadata.displayLuminance = av_q2d(display.min_luminance)...max(av_q2d(display.max_luminance), av_q2d(display.min_luminance))
            }
        }
        if let level = sideData(parameters, AV_PKT_DATA_CONTENT_LIGHT_LEVEL, as: AVContentLightMetadata.self) {
            metadata.maxCLL = Int(level.MaxCLL)
            metadata.maxFALL = Int(level.MaxFALL)
        }
        return metadata.isEmpty ? nil : metadata
    }

    private static func sideData<T>(_ parameters: AVCodecParameters, _ type: AVPacketSideDataType, as _: T.Type) -> T? {
        guard let side = av_packet_side_data_get(parameters.coded_side_data, parameters.nb_coded_side_data, type),
              let data = side.pointee.data, side.pointee.size >= MemoryLayout<T>.size else { return nil }
        return UnsafeRawPointer(data).loadUnaligned(as: T.self)
    }

    private static func geometry(_ stream: UnsafeMutablePointer<AVStream>, fallback: PixelAspectRatio?) -> FrameGeometry {
        let parameters = stream.pointee.codecpar.pointee
        var geometry = FrameGeometry()
        let ratio = stream.pointee.sample_aspect_ratio.num > 0 ? stream.pointee.sample_aspect_ratio : parameters.sample_aspect_ratio
        if ratio.num > 0, ratio.den > 0 {
            geometry.pixelAspectRatio = PixelAspectRatio(ratio.num, ratio.den)
        } else if let fallback {
            geometry.pixelAspectRatio = fallback
        }
        if let side = av_packet_side_data_get(parameters.coded_side_data, parameters.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX),
           let data = side.pointee.data, side.pointee.size >= 9 * 4 {
            let matrix = UnsafeRawPointer(data)
            let entry = { (index: Int) in Double(matrix.loadUnaligned(fromByteOffset: index * 4, as: Int32.self)) }
            (geometry.rotation, geometry.mirrored) = orientation(xx: entry(0), xy: entry(1), yx: entry(3), yy: entry(4))
        }
        return geometry
    }

    /// Display matrix `(xx xy; yx yy)` maps `(x, y)` to `(xx·x + yx·y, xy·x + yy·y)` with y down.
    /// A clockwise turn by θ is `(cos θ, sin θ; −sin θ, cos θ)`; mirroring first negates the first row,
    /// so the determinant's sign gives the mirror and `atan2(−yx, yy)` the angle in both cases.
    static func orientation(xx: Double, xy: Double, yx: Double, yy: Double) -> (Rotation, Bool) {
        let degrees = atan2(-yx, yy) * 180 / .pi
        let quarterTurns = Int((degrees / 90).rounded())
        return (Rotation(degrees: quarterTurns * 90) ?? .none, xx * yy - xy * yx < 0)
    }

    /// The container's rate, `nil` without one (the caller falls back to the SPS timing's, for MPEG-TS); soft
    /// telecine's comes from `SoftTelecine`. The average is the timestamps' mean, e.g. 1532115000/63901963 for
    /// 24000/1001 in MP4, so the nominal rate replaces it when they agree: scripts that multiply the rate (SVP) overflow
    /// on the average's terms. Interlaced streams' nominal rate is the field rate, so the average stays.
    static func frameRate(average: AVRational, nominal: AVRational) -> FrameRate? {
        let isValid = { (rate: AVRational) in rate.num > 0 && rate.den > 0 }
        if isValid(average), isValid(nominal),
           abs(Double(average.num) * Double(nominal.den) / (Double(average.den) * Double(nominal.num)) - 1) < 1e-4 {
            return FrameRate(nominal.num, nominal.den)
        }
        return [average, nominal].first(where: isValid).map { FrameRate($0.num, $0.den) }
    }

    /// MOV `fiel` and Matroska FieldOrder. `nil` for the swapped orders (FFmpeg's TB, BT): muxers disagree on which
    /// field they mean comes first (FFmpeg writes TB for top field first).
    static func fieldOrder(_ order: AVFieldOrder) -> FieldOrder? {
        switch order {
        case AV_FIELD_PROGRESSIVE: .progressive
        case AV_FIELD_TT: .topFieldFirst
        case AV_FIELD_BB: .bottomFieldFirst
        default: nil
        }
    }

    /// Codecs without interlacing, and MPEG-2's `progressive_sequence`; H.264 and HEVC come from `ParameterSets`.
    private static func codedFieldOrder(_ codec: CodecID, _ extradata: [UInt8]) -> FieldOrder? {
        switch codec {
        case .vp8, .vp9, .av1: .progressive
        case .mpeg2Video: MPEG2Header.fieldOrder(extradata)
        default: nil
        }
    }
}
