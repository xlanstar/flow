//! Media descriptions, as flow_module.h's structs carry them. H.273 code points stay numbers: the ABI passes them as is.

use crate::abi::{AbiStruct, flow_str, slice, string};
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::ptr::{self, NonNull};

/// `value / timescale` seconds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct MediaTime {
    pub value: i64,
    /// Positive.
    pub timescale: i32,
}

impl MediaTime {
    pub const ZERO: Self = Self { value: 0, timescale: 1 };

    /// Panics unless `timescale` is positive.
    pub const fn new(value: i64, timescale: i32) -> Self {
        assert!(timescale > 0, "MediaTime needs a positive timescale");
        Self { value, timescale }
    }

    pub fn seconds(self) -> f64 {
        self.value as f64 / f64::from(self.timescale)
    }

    /// `None` for none, including a negative timescale.
    pub(crate) fn from_flow(time: FlowTime) -> Option<Self> {
        (time.timescale > 0).then_some(Self { value: time.value, timescale: time.timescale })
    }

    pub(crate) fn flow(time: Option<Self>) -> FlowTime {
        time.map_or(FlowTime { value: 0, timescale: 0 }, |time| FlowTime {
            value: time.value,
            timescale: time.timescale,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct PixelSize {
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct PixelRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Rational {
    pub numerator: i32,
    pub denominator: i32,
}

impl Rational {
    pub const ONE: Self = Self { numerator: 1, denominator: 1 };

    pub const fn new(numerator: i32, denominator: i32) -> Self {
        Self { numerator, denominator }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum ColorRange {
    #[default]
    Limited,
    Full,
}

/// H.273 code points, 2 for unspecified.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ColorInfo {
    pub primaries: u8,
    pub transfer: u8,
    pub matrix: u8,
    pub range: ColorRange,
    /// H.273 Chroma420SampleLocType; `None` if unspecified.
    pub chroma_location: Option<u8>,
}

impl Default for ColorInfo {
    fn default() -> Self {
        Self { primaries: 2, transfer: 2, matrix: 2, range: ColorRange::Limited, chroma_location: None }
    }
}

impl ColorInfo {
    pub(crate) fn raw_range(&self) -> u8 {
        if self.range == ColorRange::Full { FLOW_COLOR_RANGE_FULL } else { FLOW_COLOR_RANGE_LIMITED }
    }

    pub(crate) fn raw_chroma_location(&self) -> u8 {
        self.chroma_location.unwrap_or(FLOW_CHROMA_LOCATION_UNSPECIFIED)
    }
}

/// How a stored picture is displayed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FrameGeometry {
    /// Clockwise degrees (0, 90, 180, 270), applied after `mirrored`.
    pub rotation: i32,
    /// Horizontal flip of the stored picture.
    pub mirrored: bool,
    /// Displayed width of one stored pixel ÷ its height.
    pub pixel_aspect_ratio: Rational,
}

impl Default for FrameGeometry {
    fn default() -> Self {
        Self { rotation: 0, mirrored: false, pixel_aspect_ratio: Rational::ONE }
    }
}

/// SMPTE ST 2086 mastering display and CTA-861.3 content light level.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct HdrMetadata {
    /// Red, green, and blue primaries, then the white point, as CIE 1931 (x, y); `None` if not signaled.
    pub display_primaries: Option<[[f64; 2]; 4]>,
    /// Minimum and maximum, cd/m²; `None` if not signaled.
    pub display_luminance: Option<(f64, f64)>,
    /// cd/m²; 0 if unknown.
    pub max_cll: i32,
    pub max_fall: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ChromaFormat {
    Monochrome,
    /// log2 of luma samples per chroma sample.
    Subsampled {
        log2_horizontal: u8,
        log2_vertical: u8,
    },
}

impl ChromaFormat {
    pub const YUV420: Self = Self::Subsampled { log2_horizontal: 1, log2_vertical: 1 };
    pub const YUV422: Self = Self::Subsampled { log2_horizontal: 1, log2_vertical: 0 };
    pub const YUV444: Self = Self::Subsampled { log2_horizontal: 0, log2_vertical: 0 };
}

/// Compressed video stream parameters.
#[derive(Debug, Clone, PartialEq)]
pub struct VideoFormat {
    /// FFmpeg codec name, e.g. `hevc`.
    pub codec: String,
    /// Container's FourCC for the codec.
    pub codec_tag: Option<u32>,
    /// As the bitstream signals it (H.264 profile_idc, HEVC general_profile_idc, VP9 profile).
    pub profile: Option<i32>,
    pub level: Option<i32>,
    /// Luma bit depth.
    pub bit_depth: i32,
    pub chroma_format: Option<ChromaFormat>,
    pub chroma_bit_depth: Option<i32>,
    /// After cropping, in stored orientation.
    pub size: PixelSize,
    pub color: ColorInfo,
    pub hdr: Option<HdrMetadata>,
    pub geometry: FrameGeometry,
    /// Nominal frames per second; `None` if unknown or variable.
    pub frame_rate: Option<Rational>,
    /// H.264 max_num_reorder_frames, HEVC sps_max_num_reorder_pics.
    pub reorder_depth: Option<i32>,
    /// Codec configuration record: avcC, hvcC, av1C; for VP9 the vpcC box payload.
    pub extradata: Vec<u8>,
}

impl VideoFormat {
    /// 8-bit 4:2:0 of `codec` and `size`, everything else unknown.
    pub fn new(codec: impl Into<String>, size: PixelSize) -> Self {
        Self {
            codec: codec.into(),
            codec_tag: None,
            profile: None,
            level: None,
            bit_depth: 8,
            chroma_format: Some(ChromaFormat::YUV420),
            chroma_bit_depth: None,
            size,
            color: ColorInfo::default(),
            hdr: None,
            geometry: FrameGeometry::default(),
            frame_rate: None,
            reorder_depth: None,
            extradata: Vec::new(),
        }
    }
}

/// Compressed audio stream parameters.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AudioFormat {
    pub codec: String,
    pub codec_tag: Option<u32>,
    pub sample_rate: i32,
    pub channel_count: i32,
    /// Speaker positions, bit n FFmpeg's AVChannel n, channels in bit order; `None` if unknown or not in bit order.
    pub channel_mask: Option<u64>,
    /// Bytes per coded block (FFmpeg's block_align).
    pub block_align: Option<i32>,
    /// AudioSpecificConfig, magic cookie.
    pub extradata: Vec<u8>,
}

impl AudioFormat {
    pub fn new(codec: impl Into<String>, sample_rate: i32, channel_count: i32) -> Self {
        Self {
            codec: codec.into(),
            codec_tag: None,
            sample_rate,
            channel_count,
            channel_mask: None,
            block_align: None,
            extradata: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SubtitleFormat {
    pub codec: String,
    pub codec_tag: Option<u32>,
    /// Canvas of bitmap subtitles or the text box of timed text.
    pub size: Option<PixelSize>,
    /// tx3g sample description, ASS header, VobSub palette.
    pub extradata: Vec<u8>,
}

impl SubtitleFormat {
    pub fn new(codec: impl Into<String>) -> Self {
        Self { codec: codec.into(), codec_tag: None, size: None, extradata: Vec::new() }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum TrackFormat {
    Video(VideoFormat),
    Audio(AudioFormat),
    Subtitle(SubtitleFormat),
    Other,
}

/// One stream of a container.
#[derive(Debug, Clone, PartialEq)]
pub struct Track {
    /// Matches `Packet::track_index`.
    pub index: i32,
    pub format: TrackFormat,
    pub duration: Option<MediaTime>,
    pub is_default: bool,
    /// BCP 47 or ISO 639 code from the container.
    pub language: Option<String>,
    pub title: Option<String>,
}

impl Track {
    pub fn new(index: i32, format: TrackFormat) -> Self {
        Self { index, format, duration: None, is_default: false, language: None, title: None }
    }
}

/// A file embedded in the container, e.g. a font for subtitles.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Attachment {
    pub name: String,
    pub mime_type: Option<String>,
    pub data: Vec<u8>,
}

/// A decoded Y'CbCr layout in IOSurface-backed `CVPixelBuffer`s (`FLOW_PIXEL_FORMAT_*`), named by the CoreVideo pixel
/// format type of the video range; a full-range frame's buffer has CoreVideo's full-range type where one exists.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct VideoPixelFormat(pub u32);

impl VideoPixelFormat {
    /// 8-bit 4:2:0, Y' plane and interleaved CbCr plane.
    pub const NV12: Self = Self(FLOW_PIXEL_FORMAT_NV12);
    /// 10-bit 4:2:0, bi-planar, in the high bits.
    pub const P010: Self = Self(FLOW_PIXEL_FORMAT_P010);
    pub const NV16: Self = Self(FLOW_PIXEL_FORMAT_NV16);
    pub const P210: Self = Self(FLOW_PIXEL_FORMAT_P210);
    pub const NV24: Self = Self(FLOW_PIXEL_FORMAT_NV24);
    pub const P410: Self = Self(FLOW_PIXEL_FORMAT_P410);
    /// 8-bit luma only; chroma is neutral.
    pub const GRAY: Self = Self(FLOW_PIXEL_FORMAT_GRAY);
    pub const GRAY10: Self = Self(FLOW_PIXEL_FORMAT_GRAY10);
    /// 8-bit 4:2:0, Y', Cb, and Cr planes, FFmpeg's yuv420p.
    pub const YUV420P: Self = Self(FLOW_PIXEL_FORMAT_YUV420P);
    pub const YUV422P: Self = Self(FLOW_PIXEL_FORMAT_YUV422P);
    pub const YUV444P: Self = Self(FLOW_PIXEL_FORMAT_YUV444P);
    /// 10-bit 4:2:0, three planes, in the low bits, FFmpeg's yuv420p10le.
    pub const YUV420P10: Self = Self(FLOW_PIXEL_FORMAT_YUV420P10);
    pub const YUV422P10: Self = Self(FLOW_PIXEL_FORMAT_YUV422P10);
    pub const YUV444P10: Self = Self(FLOW_PIXEL_FORMAT_YUV444P10);
}

/// How a decoder factory handles a format; `Hardware` is preferred over `Software`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum DecoderSupport {
    /// With a short English phrase for logs, e.g. `"12-bit is not supported"`.
    None(String),
    Software,
    Hardware,
}

/// Confidence that a demuxer handles a source; higher wins.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ProbeScore(pub i32);

impl ProbeScore {
    pub const UNSUPPORTED: Self = Self(FLOW_PROBE_UNSUPPORTED);
    /// Matched by file extension only.
    pub const FILE_EXTENSION: Self = Self(FLOW_PROBE_FILE_EXTENSION);
    /// Matched by content signature.
    pub const CERTAIN: Self = Self(FLOW_PROBE_CERTAIN);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SeekMode {
    /// The keyframe at or before the target.
    Keyframe,
    /// Flow trims to the target itself; the demuxer seeks as for `Keyframe`.
    Exact,
}

/// Interleaved native-endian `f32` samples.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PcmFormat {
    pub sample_rate: i32,
    pub channel_count: i32,
    /// For passthrough, the FFmpeg codec name of the IEC 61937 bursts the samples carry; `None` for decoded audio.
    pub passthrough: Option<String>,
}

/// A `CVPixelBuffer`, counted by CF rules: cloning retains, dropping releases.
pub struct PixelBuffer(NonNull<__CVBuffer>);

// CoreVideo buffers are retained and released on any thread.
unsafe impl Send for PixelBuffer {}
unsafe impl Sync for PixelBuffer {}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRetain(object: *const c_void) -> *const c_void;
    fn CFRelease(object: *const c_void);
}

impl PixelBuffer {
    /// Takes the count of a buffer from a Create or Copy function; `None` for NULL.
    ///
    /// # Safety
    /// `buffer` is a `CVPixelBufferRef` whose count the caller owns.
    pub unsafe fn from_create_rule(buffer: CVPixelBufferRef) -> Option<Self> {
        NonNull::new(buffer).map(Self)
    }

    /// Retains a buffer from a Get function; `None` for NULL.
    ///
    /// # Safety
    /// `buffer` is a live `CVPixelBufferRef`.
    pub unsafe fn from_get_rule(buffer: CVPixelBufferRef) -> Option<Self> {
        let buffer = NonNull::new(buffer)?;
        unsafe { CFRetain(buffer.as_ptr().cast()) };
        Some(Self(buffer))
    }

    /// Borrowed: valid while this lives.
    pub fn as_ptr(&self) -> CVPixelBufferRef {
        self.0.as_ptr()
    }
}

impl Clone for PixelBuffer {
    fn clone(&self) -> Self {
        unsafe { CFRetain(self.0.as_ptr().cast()) };
        Self(self.0)
    }
}

impl Drop for PixelBuffer {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0.as_ptr().cast()) };
    }
}

// MARK: From Flow

/// The extradata of a format; empty for none.
unsafe fn extradata(data: *const u8, size: u64) -> Vec<u8> {
    unsafe { slice(data, size) }.to_vec()
}

/// `bytes` for the ABI: NULL for none.
pub(crate) fn data_pointer(bytes: &[u8]) -> *const u8 {
    if bytes.is_empty() { ptr::null() } else { bytes.as_ptr() }
}

fn optional(text: String) -> Option<String> {
    (!text.is_empty()).then_some(text)
}

impl VideoFormat {
    /// # Safety
    /// `format` and what it points to are valid during the call.
    pub(crate) unsafe fn from_flow(format: *const FlowVideoFormat) -> Self {
        let flow = unsafe { FlowVideoFormat::read(format) };
        let hdr = (!flow.hdr.is_null()).then(|| {
            let hdr = unsafe { FlowHDRMetadata::read(flow.hdr) };
            let primaries = hdr.display_primaries;
            HdrMetadata {
                display_primaries: primaries.iter().any(|value| *value != 0.0).then(|| {
                    [
                        [primaries[0], primaries[1]],
                        [primaries[2], primaries[3]],
                        [primaries[4], primaries[5]],
                        [primaries[6], primaries[7]],
                    ]
                }),
                display_luminance: (hdr.display_luminance_min != 0.0 || hdr.display_luminance_max != 0.0)
                    .then_some((hdr.display_luminance_min, hdr.display_luminance_max)),
                max_cll: hdr.max_cll,
                max_fall: hdr.max_fall,
            }
        });
        Self {
            codec: unsafe { string(flow.codec) },
            codec_tag: (flow.codec_tag != 0).then_some(flow.codec_tag),
            profile: (flow.profile >= 0).then_some(flow.profile),
            level: (flow.level >= 0).then_some(flow.level),
            bit_depth: flow.bit_depth,
            chroma_format: match flow.chroma_format {
                FLOW_CHROMA_MONOCHROME => Some(ChromaFormat::Monochrome),
                FLOW_CHROMA_SUBSAMPLED => Some(ChromaFormat::Subsampled {
                    log2_horizontal: flow.chroma_log2_horizontal,
                    log2_vertical: flow.chroma_log2_vertical,
                }),
                _ => None,
            },
            chroma_bit_depth: (flow.chroma_bit_depth > 0).then_some(flow.chroma_bit_depth),
            size: PixelSize { width: flow.width, height: flow.height },
            color: ColorInfo {
                primaries: flow.color_primaries,
                transfer: flow.color_transfer,
                matrix: flow.color_matrix,
                range: if flow.color_range == FLOW_COLOR_RANGE_FULL { ColorRange::Full } else { ColorRange::Limited },
                chroma_location: (flow.chroma_location != FLOW_CHROMA_LOCATION_UNSPECIFIED)
                    .then_some(flow.chroma_location),
            },
            hdr,
            geometry: FrameGeometry {
                rotation: flow.rotation,
                mirrored: flow.mirrored != 0,
                pixel_aspect_ratio: if flow.pixel_aspect_numerator > 0 && flow.pixel_aspect_denominator > 0 {
                    Rational::new(flow.pixel_aspect_numerator, flow.pixel_aspect_denominator)
                } else {
                    Rational::ONE
                },
            },
            frame_rate: (flow.frame_rate_numerator > 0 && flow.frame_rate_denominator > 0)
                .then(|| Rational::new(flow.frame_rate_numerator, flow.frame_rate_denominator)),
            reorder_depth: (flow.reorder_depth >= 0).then_some(flow.reorder_depth),
            extradata: unsafe { extradata(flow.extradata, flow.extradata_size) },
        }
    }
}

impl AudioFormat {
    /// # Safety
    /// `format` and what it points to are valid during the call.
    pub(crate) unsafe fn from_flow(format: *const FlowAudioFormat) -> Self {
        let flow = unsafe { FlowAudioFormat::read(format) };
        Self {
            codec: unsafe { string(flow.codec) },
            codec_tag: (flow.codec_tag != 0).then_some(flow.codec_tag),
            sample_rate: flow.sample_rate,
            channel_count: flow.channel_count,
            channel_mask: (flow.channel_mask != 0).then_some(flow.channel_mask),
            block_align: (flow.block_align > 0).then_some(flow.block_align),
            extradata: unsafe { extradata(flow.extradata, flow.extradata_size) },
        }
    }
}

impl SubtitleFormat {
    /// # Safety
    /// `format` and what it points to are valid during the call.
    pub(crate) unsafe fn from_flow(format: *const FlowSubtitleFormat) -> Self {
        let flow = unsafe { FlowSubtitleFormat::read(format) };
        Self {
            codec: unsafe { string(flow.codec) },
            codec_tag: (flow.codec_tag != 0).then_some(flow.codec_tag),
            size: (flow.width > 0 && flow.height > 0).then_some(PixelSize { width: flow.width, height: flow.height }),
            extradata: unsafe { extradata(flow.extradata, flow.extradata_size) },
        }
    }
}

impl PcmFormat {
    /// # Safety
    /// `format` is valid during the call.
    pub(crate) unsafe fn from_flow(format: *const FlowPCMFormat) -> Self {
        let flow = unsafe { FlowPCMFormat::read(format) };
        Self {
            sample_rate: flow.sample_rate,
            channel_count: flow.channel_count,
            passthrough: optional(unsafe { string(flow.passthrough) }),
        }
    }

    /// Points into `self`.
    pub(crate) fn flow(&self) -> FlowPCMFormat {
        FlowPCMFormat {
            sample_rate: self.sample_rate,
            channel_count: self.channel_count,
            passthrough: self.passthrough.as_deref().map_or_else(FlowStr::default, flow_str),
            ..FlowPCMFormat::empty()
        }
    }
}

// MARK: To Flow

/// A track as the FlowTrack it is converted to once, and what that points into: valid while this lives, as `track` is
/// immutable and its formats boxed.
pub(crate) struct FlowTrackStorage {
    pub(crate) flow: FlowTrack,
    _track: Box<Track>,
    _video: Option<Box<(FlowVideoFormat, FlowHDRMetadata)>>,
    _audio: Option<Box<FlowAudioFormat>>,
    _subtitle: Option<Box<FlowSubtitleFormat>>,
}

fn optional_str(text: &Option<String>) -> FlowStr {
    text.as_deref().map_or_else(FlowStr::default, flow_str)
}

impl FlowTrackStorage {
    pub(crate) fn new(track: Track) -> Self {
        let track = Box::new(track);
        let mut flow = FlowTrack {
            index: track.index,
            duration: MediaTime::flow(track.duration),
            is_default: u8::from(track.is_default),
            language: optional_str(&track.language),
            title: optional_str(&track.title),
            ..FlowTrack::empty()
        };
        let (mut video, mut audio, mut subtitle) = (None, None, None);
        match &track.format {
            TrackFormat::Video(format) => {
                let mut boxed = Box::new((video_format(format), hdr_metadata(format.hdr.as_ref())));
                if format.hdr.is_some() {
                    boxed.0.hdr = ptr::from_ref(&boxed.1);
                }
                flow.kind = FLOW_TRACK_VIDEO;
                flow.video = ptr::from_ref(&boxed.0);
                video = Some(boxed);
            }
            TrackFormat::Audio(format) => {
                let boxed = Box::new(FlowAudioFormat {
                    codec_tag: format.codec_tag.unwrap_or(0),
                    codec: flow_str(&format.codec),
                    sample_rate: format.sample_rate,
                    channel_count: format.channel_count,
                    channel_mask: format.channel_mask.unwrap_or(0),
                    block_align: format.block_align.unwrap_or(0),
                    extradata: data_pointer(&format.extradata),
                    extradata_size: format.extradata.len() as u64,
                    ..FlowAudioFormat::empty()
                });
                flow.kind = FLOW_TRACK_AUDIO;
                flow.audio = ptr::from_ref(&*boxed);
                audio = Some(boxed);
            }
            TrackFormat::Subtitle(format) => {
                let size = format.size.unwrap_or(PixelSize { width: 0, height: 0 });
                let boxed = Box::new(FlowSubtitleFormat {
                    codec_tag: format.codec_tag.unwrap_or(0),
                    codec: flow_str(&format.codec),
                    width: size.width,
                    height: size.height,
                    extradata: data_pointer(&format.extradata),
                    extradata_size: format.extradata.len() as u64,
                    ..FlowSubtitleFormat::empty()
                });
                flow.kind = FLOW_TRACK_SUBTITLE;
                flow.subtitle = ptr::from_ref(&*boxed);
                subtitle = Some(boxed);
            }
            TrackFormat::Other => flow.kind = FLOW_TRACK_OTHER,
        }
        Self { flow, _track: track, _video: video, _audio: audio, _subtitle: subtitle }
    }
}

fn video_format(format: &VideoFormat) -> FlowVideoFormat {
    let (chroma_format, log2_horizontal, log2_vertical) = match format.chroma_format {
        None => (FLOW_CHROMA_UNKNOWN, 0, 0),
        Some(ChromaFormat::Monochrome) => (FLOW_CHROMA_MONOCHROME, 0, 0),
        Some(ChromaFormat::Subsampled { log2_horizontal, log2_vertical }) => {
            (FLOW_CHROMA_SUBSAMPLED, log2_horizontal, log2_vertical)
        }
    };
    let frame_rate = format.frame_rate.unwrap_or(Rational::new(0, 0));
    FlowVideoFormat {
        codec_tag: format.codec_tag.unwrap_or(0),
        codec: flow_str(&format.codec),
        profile: format.profile.unwrap_or(-1),
        level: format.level.unwrap_or(-1),
        bit_depth: format.bit_depth,
        chroma_bit_depth: format.chroma_bit_depth.unwrap_or(0),
        width: format.size.width,
        height: format.size.height,
        rotation: format.geometry.rotation,
        pixel_aspect_numerator: format.geometry.pixel_aspect_ratio.numerator,
        pixel_aspect_denominator: format.geometry.pixel_aspect_ratio.denominator,
        frame_rate_numerator: frame_rate.numerator,
        frame_rate_denominator: frame_rate.denominator,
        reorder_depth: format.reorder_depth.unwrap_or(-1),
        chroma_format,
        chroma_log2_horizontal: log2_horizontal,
        chroma_log2_vertical: log2_vertical,
        color_primaries: format.color.primaries,
        color_transfer: format.color.transfer,
        color_matrix: format.color.matrix,
        color_range: format.color.raw_range(),
        chroma_location: format.color.raw_chroma_location(),
        mirrored: u8::from(format.geometry.mirrored),
        hdr: ptr::null(),
        extradata: data_pointer(&format.extradata),
        extradata_size: format.extradata.len() as u64,
        ..FlowVideoFormat::empty()
    }
}

fn hdr_metadata(hdr: Option<&HdrMetadata>) -> FlowHDRMetadata {
    let Some(hdr) = hdr else { return FlowHDRMetadata::empty() };
    let primaries = hdr.display_primaries.unwrap_or_default();
    let (minimum, maximum) = hdr.display_luminance.unwrap_or_default();
    FlowHDRMetadata {
        max_cll: hdr.max_cll,
        max_fall: hdr.max_fall,
        display_primaries: [
            primaries[0][0],
            primaries[0][1],
            primaries[1][0],
            primaries[1][1],
            primaries[2][0],
            primaries[2][1],
            primaries[3][0],
            primaries[3][1],
        ],
        display_luminance_min: minimum,
        display_luminance_max: maximum,
        ..FlowHDRMetadata::empty()
    }
}

/// An attachment as its FlowAttachment, pointing into the boxed attachment.
pub(crate) struct FlowAttachmentStorage {
    pub(crate) flow: FlowAttachment,
    _attachment: Box<Attachment>,
}

impl FlowAttachmentStorage {
    pub(crate) fn new(attachment: Attachment) -> Self {
        let attachment = Box::new(attachment);
        let flow = FlowAttachment {
            name: flow_str(&attachment.name),
            mime_type: optional_str(&attachment.mime_type),
            data: data_pointer(&attachment.data),
            data_size: attachment.data.len() as u64,
            ..FlowAttachment::empty()
        };
        Self { flow, _attachment: attachment }
    }
}

// MARK: From a module, for testing::TestHost

impl ColorInfo {
    #[cfg(feature = "testing")]
    pub(crate) fn from_raw(primaries: u8, transfer: u8, matrix: u8, range: u8, chroma_location: u8) -> Self {
        Self {
            primaries,
            transfer,
            matrix,
            range: if range == FLOW_COLOR_RANGE_FULL { ColorRange::Full } else { ColorRange::Limited },
            chroma_location: (chroma_location != FLOW_CHROMA_LOCATION_UNSPECIFIED).then_some(chroma_location),
        }
    }
}

impl Track {
    /// # Safety
    /// What `track` points to is valid during the call.
    #[cfg(feature = "testing")]
    pub(crate) unsafe fn from_flow(track: &FlowTrack) -> Self {
        let format = match track.kind {
            FLOW_TRACK_VIDEO if !track.video.is_null() => {
                TrackFormat::Video(unsafe { VideoFormat::from_flow(track.video) })
            }
            FLOW_TRACK_AUDIO if !track.audio.is_null() => {
                TrackFormat::Audio(unsafe { AudioFormat::from_flow(track.audio) })
            }
            FLOW_TRACK_SUBTITLE if !track.subtitle.is_null() => {
                TrackFormat::Subtitle(unsafe { SubtitleFormat::from_flow(track.subtitle) })
            }
            _ => TrackFormat::Other,
        };
        Self {
            index: track.index,
            format,
            duration: MediaTime::from_flow(track.duration),
            is_default: track.is_default != 0,
            language: optional(unsafe { string(track.language) }),
            title: optional(unsafe { string(track.title) }),
        }
    }
}

impl Attachment {
    /// # Safety
    /// What `attachment` points to is valid during the call.
    #[cfg(feature = "testing")]
    pub(crate) unsafe fn from_flow(attachment: &FlowAttachment) -> Self {
        Self {
            name: unsafe { string(attachment.name) },
            mime_type: optional(unsafe { string(attachment.mime_type) }),
            data: unsafe { extradata(attachment.data, attachment.data_size) },
        }
    }
}
