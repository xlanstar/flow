/// Codec of a stream. Names follow FFmpeg's codec descriptor names (`ffprobe -codecs`), which mpv and most tools share,
/// so demuxers and decoders agree on codecs without a constant here. FlowMedia does not depend on FFmpeg.
// Encodable only, for MCP, like `PlayerTrack`.
public struct CodecID: RawRepresentable, Sendable, Hashable, Encodable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

extension CodecID {
    public static let h264 = CodecID("h264")
    public static let hevc = CodecID("hevc")
    public static let av1 = CodecID("av1")
    public static let vp9 = CodecID("vp9")
    public static let prores = CodecID("prores")
    public static let aac = CodecID("aac")
    public static let mp3 = CodecID("mp3")
    public static let alac = CodecID("alac")
    public static let flac = CodecID("flac")
    public static let opus = CodecID("opus")
    public static let ac3 = CodecID("ac3")
    public static let eac3 = CodecID("eac3")
    public static let dts = CodecID("dts")
    public static let truehd = CodecID("truehd")
    /// Text subtitles: MP4 timed text (tx3g), SubRip, WebVTT, ASS / SSA.
    public static let movText = CodecID("mov_text")
    public static let subrip = CodecID("subrip")
    public static let webvtt = CodecID("webvtt")
    public static let ass = CodecID("ass")
    /// Bitmap subtitles: Blu-ray PGS, DVD VobSub.
    public static let pgs = CodecID("hdmv_pgs_subtitle")
    public static let dvdSubtitle = CodecID("dvd_subtitle")
    /// Uncompressed PCM: unsigned, signed, or float; bits per sample; byte order.
    public static let pcmU8 = CodecID("pcm_u8")
    public static let pcmS8 = CodecID("pcm_s8")
    public static let pcmS16LE = CodecID("pcm_s16le")
    public static let pcmS16BE = CodecID("pcm_s16be")
    public static let pcmS24LE = CodecID("pcm_s24le")
    public static let pcmS24BE = CodecID("pcm_s24be")
    public static let pcmS32LE = CodecID("pcm_s32le")
    public static let pcmS32BE = CodecID("pcm_s32be")
    public static let pcmF32LE = CodecID("pcm_f32le")
    public static let pcmF32BE = CodecID("pcm_f32be")
    public static let pcmF64LE = CodecID("pcm_f64le")
    public static let pcmF64BE = CodecID("pcm_f64be")
    /// The demuxer could not identify the codec; no decoder supports it.
    public static let unknown = CodecID("unknown")
}

/// Compressed video stream parameters; input to `VideoDecoderFactory.support(for:)`.
public struct VideoFormat: Sendable, Equatable {
    public var codec: CodecID
    /// Container's fourcc for the codec (FFmpeg's `codec_tag`), e.g. `avc1` vs `avc3`; `nil` if none.
    public var codecTag: UInt32?
    /// Profile as the bitstream signals it (H.264 `profile_idc`, HEVC `general_profile_idc`, VP9 `profile`); `nil` if
    /// unknown.
    public var profile: Int?
    public var level: Int?
    /// Luma bit depth.
    public var bitDepth: Int
    /// `nil` if unknown or not Y'CbCr (RGB, palette); no default, since it decides the frame layout.
    public var chromaFormat: ChromaFormat?
    /// May differ from `bitDepth` in H.264 / HEVC; `nil` if unknown or monochrome.
    public var chromaBitDepth: Int?
    /// Picture size after cropping, in stored orientation.
    public var size: PixelSize
    public var color: ColorInfo
    /// Static HDR metadata; `nil` if the stream signals none.
    public var hdr: HDRMetadata?
    /// From the container (display matrix) or bitstream (SAR); decoders copy it to frames.
    public var geometry: FrameGeometry
    /// Nominal frame rate, the average of the frames decoded; `nil` if unknown or variable.
    public var frameRate: FrameRate?
    /// The grid frames' times fall on where it is not `frameRate`'s: the field rate of soft telecine (60000/1001 for
    /// NTSC film at 24000/1001); `nil` otherwise. Display pacing follows it (docs/architecture/engine.md#core-protocols).
    public var timeGrid: FrameRate?
    /// As the container or the sequence header declares it; each frame's is `VideoFrame.fields`. `nil` if neither does
    /// or the order may change per frame.
    public var fieldOrder: FieldOrder?
    /// Frames that may precede a picture in decode order and follow it in display order, as the SPS signals it: H.264
    /// `max_num_reorder_frames` (inferred from the profile, POC type, and level when absent, E.2.1), HEVC
    /// `sps_max_num_reorder_pics` of the highest sub-layer; the largest over the record's SPS. `nil` if unknown or the
    /// codec signals none.
    public var reorderDepth: Int?
    /// Codec configuration record (avcC, hvcC, av1C; for VP9 the `vpcC` box payload, version and flags included).
    public var extradata: [UInt8]

    public init(
        codec: CodecID,
        codecTag: UInt32? = nil,
        profile: Int? = nil,
        level: Int? = nil,
        bitDepth: Int = 8,
        chromaFormat: ChromaFormat?,
        chromaBitDepth: Int?,
        size: PixelSize,
        color: ColorInfo = ColorInfo(),
        hdr: HDRMetadata? = nil,
        geometry: FrameGeometry = .identity,
        frameRate: FrameRate? = nil,
        timeGrid: FrameRate? = nil,
        fieldOrder: FieldOrder? = nil,
        reorderDepth: Int? = nil,
        extradata: [UInt8] = []
    ) {
        self.codec = codec
        self.codecTag = codecTag
        self.profile = profile
        self.level = level
        self.bitDepth = bitDepth
        self.chromaFormat = chromaFormat
        self.chromaBitDepth = chromaBitDepth
        self.size = size
        self.color = color
        self.hdr = hdr
        self.geometry = geometry
        self.frameRate = frameRate
        self.timeGrid = timeGrid
        self.fieldOrder = fieldOrder
        self.reorderDepth = reorderDepth
        self.extradata = extradata
    }

    /// Coded as R'G'B': the identity matrix, without a chroma format (H.273 allows the identity with 4:4:4 alone).
    public var isRGB: Bool { color.matrix == .identity && chromaFormat == nil }
}

/// Compressed audio stream parameters.
public struct AudioFormat: Sendable, Equatable {
    public var codec: CodecID
    /// Container's fourcc for the codec (FFmpeg's `codec_tag`), e.g. `avc1` vs `avc3`; `nil` if none.
    public var codecTag: UInt32?
    public var sampleRate: Int
    public var channelLayout: ChannelLayout
    /// Bytes per coded block: a PCM frame, an ADPCM or WMA block (FFmpeg's `block_align`); `nil` if the container gives
    /// none.
    public var blockAlign: Int?
    /// Codec configuration (AudioSpecificConfig, magic cookie).
    public var extradata: [UInt8]

    public init(
        codec: CodecID,
        codecTag: UInt32? = nil,
        sampleRate: Int,
        channelLayout: ChannelLayout,
        blockAlign: Int? = nil,
        extradata: [UInt8] = []
    ) {
        self.codec = codec
        self.codecTag = codecTag
        self.sampleRate = sampleRate
        self.channelLayout = channelLayout
        self.blockAlign = blockAlign
        self.extradata = extradata
    }

    public var channelCount: Int { channelLayout.channelCount }
}

/// Subtitle stream parameters; input to `SubtitleDecoderFactory.support(for:)`.
public struct SubtitleFormat: Sendable, Equatable {
    public var codec: CodecID
    /// Container's fourcc for the codec (FFmpeg's `codec_tag`), e.g. `avc1` vs `avc3`; `nil` if none.
    public var codecTag: UInt32?
    /// Codec configuration (tx3g sample description, ASS header, VobSub palette).
    public var extradata: [UInt8]
    /// Canvas of bitmap subtitles, or the text box of timed text; `nil` if the container gives none.
    public var size: PixelSize?

    public init(codec: CodecID, codecTag: UInt32? = nil, extradata: [UInt8] = [], size: PixelSize? = nil) {
        self.codec = codec
        self.codecTag = codecTag
        self.extradata = extradata
        self.size = size
    }
}

/// One stream of a container.
public struct Track: Sendable, Equatable {
    public enum Format: Sendable, Equatable {
        case video(VideoFormat)
        case audio(AudioFormat)
        case subtitle(SubtitleFormat)
        /// Data or attachment streams; never played.
        case other
    }

    /// Matches `Packet.trackIndex`.
    public var index: Int
    public var format: Format
    public var duration: MediaTime?
    public var isDefault: Bool
    /// BCP 47 or ISO 639 code from the container.
    public var language: String?
    /// Name the container gives the track, e.g. "SDH".
    public var title: String?

    public init(
        index: Int,
        format: Format,
        duration: MediaTime? = nil,
        isDefault: Bool = false,
        language: String? = nil,
        title: String? = nil
    ) {
        self.index = index
        self.format = format
        self.duration = duration
        self.isDefault = isDefault
        self.language = language
        self.title = title
    }
}
