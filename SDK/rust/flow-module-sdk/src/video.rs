use crate::abi::{AbiStruct, Revoker, Validity, drop_context, guard, into_context, report, slice};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{ColorInfo, DecoderSupport, FrameGeometry, MediaTime, PixelBuffer, VideoFormat, VideoPixelFormat};
use crate::packet::Packet;
use flow_module_sdk_sys::*;
use std::ffi::c_void;

/// Most frames a video decoder keeps after a call returns besides those in flight; Flow refuses a decoder that delays
/// more.
pub const MAX_OUTPUT_DELAY: usize = FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY as usize;

/// A decoded picture.
#[derive(Clone)]
pub struct VideoFrame {
    /// IOSurface-backed, in the decoder's `output_format` (its full-range type for full-range frames).
    pub pixel_buffer: PixelBuffer,
    pub pts: MediaTime,
    pub duration: Option<MediaTime>,
    pub color: ColorInfo,
    pub geometry: FrameGeometry,
    /// The packet's.
    pub generation: u32,
}

/// What `VideoDecoderFactory::make` takes.
#[derive(Debug, Clone, PartialEq)]
pub struct VideoDecoderConfiguration {
    pub format: VideoFormat,
    /// What the display samples; the decoder outputs its preferred one of them.
    pub accepting: Vec<VideoPixelFormat>,
    /// Most pushed frames Flow holds at once; a decoder with a bounded pool needs them plus its own references.
    pub held_frames: usize,
    /// For frames nobody waits on in real time (thumbnails): decode at a lower priority where possible.
    pub background: bool,
}

/// Where a video decoder pushes frames, from Flow; never blocks. Valid while the decoder lives; afterwards its methods
/// do nothing.
pub struct FrameSink {
    vtable: FlowFrameSink,
    validity: Validity,
}

// Flow's sink takes frames from the decode thread or the decoder's callback, while `validity` holds.
unsafe impl Send for FrameSink {}
unsafe impl Sync for FrameSink {}

impl FrameSink {
    /// Video decode thread or the decoder's callback, one at a time, in increasing PTS order. Flow retains the buffer.
    pub fn push(&self, frame: &VideoFrame) {
        let flow = FlowVideoFrame {
            generation: frame.generation,
            pixel_buffer: frame.pixel_buffer.as_ptr(),
            pts: MediaTime::flow(Some(frame.pts)),
            duration: MediaTime::flow(frame.duration),
            rotation: frame.geometry.rotation,
            pixel_aspect_numerator: frame.geometry.pixel_aspect_ratio.numerator,
            pixel_aspect_denominator: frame.geometry.pixel_aspect_ratio.denominator,
            color_primaries: frame.color.primaries,
            color_transfer: frame.color.transfer,
            color_matrix: frame.color.matrix,
            color_range: frame.color.raw_range(),
            chroma_location: frame.color.raw_chroma_location(),
            mirrored: u8::from(frame.geometry.mirrored),
            ..FlowVideoFrame::empty()
        };
        if let Some(push) = self.vtable.push {
            self.validity.with(|| unsafe { push(self.vtable.ctx, &flow) });
        }
    }

    /// Decoder's callback, after `frames_in_flight` dropped without a `push` in the same callback, so Flow can resume
    /// decoding. Extra calls are harmless.
    pub fn frames_in_flight_did_decrease(&self) {
        if let Some(decrease) = self.vtable.frames_in_flight_did_decrease {
            self.validity.with(|| unsafe { decrease(self.vtable.ctx) });
        }
    }
}

/// Makes video decoders for the formats it supports.
pub trait VideoDecoderFactory: Send + Sync + 'static {
    type Product: VideoDecoder;
    fn id(&self) -> &str;
    /// `DecoderSupport::None` also when none of the layouts the decoder can output for `format` is in `accepting`.
    fn support(&self, format: &VideoFormat, accepting: &[VideoPixelFormat]) -> DecoderSupport;
    /// Control plane. Fail to fall back to the next factory. `sink` stays valid while the decoder lives.
    fn make(&self, configuration: VideoDecoderConfiguration, sink: FrameSink) -> Result<Self::Product, ModuleError>;
}

/// Every method runs on Flow's Video decode thread, one at a time. Frames are IOSurface-backed in `output_format`, with
/// their color filled in and not converted, in increasing PTS order, with the packet's generation; a discardable packet
/// yields no frame.
pub trait VideoDecoder: Send + 'static {
    /// Stable: the layout of every frame, one of `VideoDecoderConfiguration::accepting`.
    fn output_format(&self) -> VideoPixelFormat;
    /// Stable: `false` if the decoder converts its native layout to `output_format`.
    fn output_is_native(&self) -> bool {
        true
    }
    /// Packets accepted without a frame, drop, or error back yet; 0 after `drain` and `flush`. Cheap (an atomic load).
    /// 0 by default, for decoders that push every frame before `decode` returns.
    fn frames_in_flight(&self) -> usize {
        0
    }
    /// Stable: most frames kept after a call returns besides those in flight; at most `MAX_OUTPUT_DELAY`.
    fn output_delay(&self) -> usize;
    /// May return before the frame is out. Fail only when decoding cannot go on (skip corrupt packets); fail with
    /// `ErrorCode::RESET_REQUIRED` if the decoder recovered but lost its reference frames.
    fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError>;
    /// At end of stream: pushes every pending frame before returning.
    fn drain(&mut self) -> Result<(), ModuleError>;
    /// Drops pending frames and state, keeps resources; no frame may be pushed after it returns.
    fn flush(&mut self);
}

// MARK: Bridges

struct VideoDecoderBridge<D> {
    decoder: D,
    host: ModuleHost,
    /// Last, so it revokes the sink after the decoder dropped.
    _revoker: Revoker,
}

fn video_decoder_vtable<D: VideoDecoder>(decoder: D, host: ModuleHost, revoker: Revoker) -> FlowVideoDecoder {
    /// # Safety
    /// `ctx` is the bridge's, called on the decode thread.
    unsafe fn bridge<'a, D>(ctx: *mut c_void) -> &'a mut VideoDecoderBridge<D> {
        unsafe { &mut *ctx.cast::<VideoDecoderBridge<D>>() }
    }
    unsafe extern "C" fn output_format<D: VideoDecoder>(ctx: *mut c_void) -> u32 {
        guard(0, || unsafe { bridge::<D>(ctx) }.decoder.output_format().0)
    }
    unsafe extern "C" fn output_is_native<D: VideoDecoder>(ctx: *mut c_void) -> u8 {
        guard(1, || u8::from(unsafe { bridge::<D>(ctx) }.decoder.output_is_native()))
    }
    unsafe extern "C" fn frames_in_flight<D: VideoDecoder>(ctx: *mut c_void) -> i32 {
        guard(0, || i32::try_from(unsafe { bridge::<D>(ctx) }.decoder.frames_in_flight()).unwrap_or(i32::MAX))
    }
    unsafe extern "C" fn output_delay<D: VideoDecoder>(ctx: *mut c_void) -> i32 {
        guard(0, || i32::try_from(unsafe { bridge::<D>(ctx) }.decoder.output_delay()).unwrap_or(i32::MAX))
    }
    unsafe extern "C" fn decode<D: VideoDecoder>(
        ctx: *mut c_void,
        packet: *const FlowPacket,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<D>(ctx) };
        report(&bridge.host, error, || {
            if packet.is_null() {
                return Err(ModuleError::failed("no packet"));
            }
            bridge.decoder.decode(&unsafe { Packet::borrowing(packet, bridge.host) })?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn drain<D: VideoDecoder>(ctx: *mut c_void, error: *mut FlowError) -> i32 {
        let bridge = unsafe { bridge::<D>(ctx) };
        report(&bridge.host, error, || bridge.decoder.drain().map(|()| FLOW_OK))
    }
    unsafe extern "C" fn flush<D: VideoDecoder>(ctx: *mut c_void) {
        guard((), || unsafe { bridge::<D>(ctx) }.decoder.flush());
    }
    FlowVideoDecoder {
        ctx: into_context(VideoDecoderBridge { decoder, host, _revoker: revoker }),
        output_format: Some(output_format::<D>),
        output_is_native: Some(output_is_native::<D>),
        frames_in_flight: Some(frames_in_flight::<D>),
        output_delay: Some(output_delay::<D>),
        decode: Some(decode::<D>),
        drain: Some(drain::<D>),
        flush: Some(flush::<D>),
        destroy: Some(drop_context::<VideoDecoderBridge<D>>),
        ..FlowVideoDecoder::empty()
    }
}

#[cfg(feature = "testing")]
impl VideoFrame {
    /// The frame a decoder pushed, its buffer retained; `None` without a buffer or time.
    ///
    /// # Safety
    /// `frame`'s buffer is valid during the call.
    pub(crate) unsafe fn from_flow(frame: &FlowVideoFrame) -> Option<Self> {
        Some(Self {
            pixel_buffer: unsafe { PixelBuffer::from_get_rule(frame.pixel_buffer) }?,
            pts: MediaTime::from_flow(frame.pts)?,
            duration: MediaTime::from_flow(frame.duration),
            color: ColorInfo::from_raw(
                frame.color_primaries,
                frame.color_transfer,
                frame.color_matrix,
                frame.color_range,
                frame.chroma_location,
            ),
            geometry: FrameGeometry {
                rotation: frame.rotation,
                mirrored: frame.mirrored != 0,
                pixel_aspect_ratio: crate::media::Rational::new(
                    frame.pixel_aspect_numerator,
                    frame.pixel_aspect_denominator,
                ),
            },
            generation: frame.generation,
        })
    }
}

impl DecoderSupport {
    /// What a factory's `support` returned, with the reason it set for `FLOW_SUPPORT_NONE`.
    #[cfg(feature = "testing")]
    pub(crate) fn from_raw(code: i32, reason: String) -> Self {
        match code {
            FLOW_SUPPORT_HARDWARE => Self::Hardware,
            FLOW_SUPPORT_SOFTWARE => Self::Software,
            _ => Self::None(reason),
        }
    }

    /// FLOW_SUPPORT_*, with the reason set in `reason` for `None`.
    pub(crate) fn report(&self, reason: *mut FlowError, host: &ModuleHost) -> i32 {
        match self {
            Self::Hardware => FLOW_SUPPORT_HARDWARE,
            Self::Software => FLOW_SUPPORT_SOFTWARE,
            Self::None(message) => {
                host.set_error(reason, message);
                FLOW_SUPPORT_NONE
            }
        }
    }
}

/// The `accepting` list of `support` and `make`.
unsafe fn pixel_formats(list: *const u32, count: u32) -> Vec<VideoPixelFormat> {
    unsafe { slice(list, count) }.iter().copied().map(VideoPixelFormat).collect()
}

struct VideoDecoderFactoryBridge<F> {
    factory: F,
    host: ModuleHost,
}

pub(crate) fn video_decoder_factory_vtable<F: VideoDecoderFactory>(
    factory: F,
    host: ModuleHost,
) -> FlowVideoDecoderFactory {
    unsafe extern "C" fn support<F: VideoDecoderFactory>(
        ctx: *mut c_void,
        format: *const FlowVideoFormat,
        accepting: *const u32,
        accepting_count: u32,
        reason: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<VideoDecoderFactoryBridge<F>>() };
        if format.is_null() {
            return FLOW_SUPPORT_NONE;
        }
        guard(FLOW_SUPPORT_NONE, || {
            let format = unsafe { VideoFormat::from_flow(format) };
            let accepting = unsafe { pixel_formats(accepting, accepting_count) };
            bridge.factory.support(&format, &accepting).report(reason, &bridge.host)
        })
    }
    unsafe extern "C" fn make<F: VideoDecoderFactory>(
        ctx: *mut c_void,
        configuration: *const FlowVideoDecoderConfiguration,
        sink: *const FlowFrameSink,
        decoder: *mut FlowVideoDecoder,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<VideoDecoderFactoryBridge<F>>() };
        report(&bridge.host, error, || {
            if configuration.is_null() || sink.is_null() || decoder.is_null() {
                return Err(ModuleError::failed("no configuration, sink, or decoder"));
            }
            let flow = unsafe { FlowVideoDecoderConfiguration::read(configuration) };
            if flow.format.is_null() {
                return Err(ModuleError::failed("no format"));
            }
            let configuration = VideoDecoderConfiguration {
                format: unsafe { VideoFormat::from_flow(flow.format) },
                accepting: unsafe { pixel_formats(flow.accepting, flow.accepting_count) },
                held_frames: flow.held_frames.max(0) as usize,
                background: flow.background != 0,
            };
            // A failed make drops `revoker`, revoking the sink the factory may have kept.
            let revoker = Revoker::new();
            let sink = FrameSink { vtable: unsafe { FlowFrameSink::read(sink) }, validity: revoker.validity() };
            let made = bridge.factory.make(configuration, sink)?;
            unsafe { video_decoder_vtable(made, bridge.host, revoker).write(decoder) };
            Ok(FLOW_OK)
        })
    }
    FlowVideoDecoderFactory {
        ctx: into_context(VideoDecoderFactoryBridge { factory, host }),
        support: Some(support::<F>),
        make: Some(make::<F>),
        destroy: Some(drop_context::<VideoDecoderFactoryBridge<F>>),
        ..FlowVideoDecoderFactory::empty()
    }
}
