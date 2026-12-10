use super::{Component, Components, ModuleObject, Registration, Shared, call, checked};
use crate::abi::{AbiStruct, slice, string};
use crate::error::ModuleError;
use crate::host::Capability;
use crate::media::{
    AudioFormat, DecoderSupport, FlowTrackStorage, MediaTime, PcmFormat, PixelRect, PixelSize, SubtitleFormat, Track,
    TrackFormat, VideoFormat, VideoPixelFormat,
};
use crate::packet::Packet;
use crate::subtitle::SubtitleKind;
use crate::video::{VideoDecoderConfiguration, VideoFrame};
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

/// `format` as Flow passes it, valid while the result lives.
fn flow_format(format: TrackFormat) -> FlowTrackStorage {
    FlowTrackStorage::new(Track::new(0, format))
}

/// Calls a decoder function that takes a packet, with `packet` and its owner borrowed.
fn decode(packet: &Packet, body: impl FnOnce(*const FlowPacket, *mut FlowError) -> i32) -> Result<(), ModuleError> {
    let flow = packet.borrowed_flow();
    checked(|error| body(&flow, error))
}

/// `Component` for a decoder factory wrapper, which holds its id and factory.
macro_rules! decoder_factory {
    ($name:ident, $vtable:ty, $capability:ident, $list:ident) => {
        impl Component for $name {
            type VTable = $vtable;
            const CAPABILITY: Capability = Capability::$capability;

            fn id(&self) -> &str {
                &self.id
            }

            fn new(registration: Registration<Self::VTable>, _shared: &Arc<Shared>) -> Result<Self, ModuleError> {
                let Registration { id, vtable, lifetime, .. } = registration;
                Ok(Self { id, factory: ModuleObject::new(vtable, lifetime) })
            }

            fn list(components: &mut Components) -> &mut Vec<Arc<Self>> {
                &mut components.$list
            }
        }
    };
}

// MARK: Video

/// A `FlowVideoDecoderFactory` the module registered.
pub struct TestVideoDecoderFactory {
    pub id: String,
    factory: Arc<ModuleObject<FlowVideoDecoderFactory>>,
}

decoder_factory!(TestVideoDecoderFactory, FlowVideoDecoderFactory, VIDEO_DECODER, video_decoders);

impl TestVideoDecoderFactory {
    pub fn support(&self, format: &VideoFormat, accepting: &[VideoPixelFormat]) -> DecoderSupport {
        let vtable = &self.factory.vtable;
        let support = vtable.support.expect("the SDK sets support");
        let format = flow_format(TrackFormat::Video(format.clone()));
        let accepting: Vec<u32> = accepting.iter().map(|format| format.0).collect();
        let (code, reason) = call(|reason| unsafe {
            support(vtable.ctx, format.flow.video, accepting.as_ptr(), accepting.len() as u32, reason)
        });
        DecoderSupport::from_raw(code, reason)
    }

    pub fn make(&self, configuration: &VideoDecoderConfiguration) -> Result<TestVideoDecoder, ModuleError> {
        unsafe extern "C" fn push(ctx: *mut c_void, frame: *const FlowVideoFrame) {
            let recorder = unsafe { &*ctx.cast::<FrameRecorder>() };
            let frame = unsafe { frame.as_ref() }.and_then(|frame| unsafe { VideoFrame::from_flow(frame) });
            recorder.frames.lock().unwrap_or_else(PoisonError::into_inner).extend(frame);
        }
        unsafe extern "C" fn decrease(ctx: *mut c_void) {
            unsafe { &*ctx.cast::<FrameRecorder>() }.decreases.fetch_add(1, Ordering::Relaxed);
        }
        let vtable = &self.factory.vtable;
        let make = vtable.make.expect("the SDK sets make");
        let format = flow_format(TrackFormat::Video(configuration.format.clone()));
        let accepting: Vec<u32> = configuration.accepting.iter().map(|format| format.0).collect();
        let flow = FlowVideoDecoderConfiguration {
            format: format.flow.video,
            accepting: accepting.as_ptr(),
            accepting_count: accepting.len() as u32,
            held_frames: i32::try_from(configuration.held_frames).unwrap_or(i32::MAX),
            background: u8::from(configuration.background),
            ..FlowVideoDecoderConfiguration::empty()
        };
        let recorder = Box::new(FrameRecorder { frames: Mutex::new(Vec::new()), decreases: AtomicUsize::new(0) });
        let sink = FlowFrameSink {
            ctx: ptr::from_ref(&*recorder).cast_mut().cast(),
            push: Some(push),
            frames_in_flight_did_decrease: Some(decrease),
            ..FlowFrameSink::empty()
        };
        let mut decoder = FlowVideoDecoder::empty();
        checked(|error| unsafe { make(vtable.ctx, &flow, &sink, &mut decoder, error) })?;
        Ok(TestVideoDecoder { decoder: ModuleObject::new(decoder, self.factory.lifetime.clone()), recorder })
    }
}

/// What a video decoder's FlowFrameSink received.
struct FrameRecorder {
    frames: Mutex<Vec<VideoFrame>>,
    decreases: AtomicUsize,
}

/// A `FlowVideoDecoder` the module made; destroyed when dropped. Records the frames it pushes.
pub struct TestVideoDecoder {
    decoder: Arc<ModuleObject<FlowVideoDecoder>>,
    /// After `decoder`: valid until it is destroyed.
    recorder: Box<FrameRecorder>,
}

impl TestVideoDecoder {
    pub fn output_format(&self) -> VideoPixelFormat {
        let vtable = &self.decoder.vtable;
        VideoPixelFormat(vtable.output_format.map_or(0, |format| unsafe { format(vtable.ctx) }))
    }

    pub fn output_is_native(&self) -> bool {
        let vtable = &self.decoder.vtable;
        vtable.output_is_native.is_none_or(|native| unsafe { native(vtable.ctx) } != 0)
    }

    pub fn output_delay(&self) -> usize {
        let vtable = &self.decoder.vtable;
        vtable.output_delay.map_or(0, |delay| unsafe { delay(vtable.ctx) }.max(0) as usize)
    }

    pub fn frames_in_flight(&self) -> usize {
        let vtable = &self.decoder.vtable;
        vtable.frames_in_flight.map_or(0, |count| unsafe { count(vtable.ctx) }.max(0) as usize)
    }

    pub fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError> {
        let vtable = &self.decoder.vtable;
        let decode_packet = vtable.decode.expect("the SDK sets decode");
        decode(packet, |packet, error| unsafe { decode_packet(vtable.ctx, packet, error) })
    }

    pub fn drain(&mut self) -> Result<(), ModuleError> {
        let vtable = &self.decoder.vtable;
        let drain = vtable.drain.expect("the SDK sets drain");
        checked(|error| unsafe { drain(vtable.ctx, error) })
    }

    pub fn flush(&mut self) {
        let vtable = &self.decoder.vtable;
        if let Some(flush) = vtable.flush {
            unsafe { flush(vtable.ctx) };
        }
    }

    /// Frames pushed so far, in push order; those without a buffer or time are left out.
    pub fn frames(&self) -> Vec<VideoFrame> {
        self.recorder.frames.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// Calls of `FrameSink::frames_in_flight_did_decrease`.
    pub fn frames_in_flight_decreases(&self) -> usize {
        self.recorder.decreases.load(Ordering::Relaxed)
    }
}

// MARK: Audio

/// One `PcmSink::write`.
#[derive(Debug, Clone, PartialEq)]
pub struct PcmWrite {
    pub samples: Vec<f32>,
    pub pts: Option<MediaTime>,
}

/// A `FlowAudioDecoderFactory` the module registered.
pub struct TestAudioDecoderFactory {
    pub id: String,
    factory: Arc<ModuleObject<FlowAudioDecoderFactory>>,
}

decoder_factory!(TestAudioDecoderFactory, FlowAudioDecoderFactory, AUDIO_DECODER, audio_decoders);

impl TestAudioDecoderFactory {
    pub fn support(&self, format: &AudioFormat) -> DecoderSupport {
        let vtable = &self.factory.vtable;
        let support = vtable.support.expect("the SDK sets support");
        let format = flow_format(TrackFormat::Audio(format.clone()));
        let (code, reason) = call(|reason| unsafe { support(vtable.ctx, format.flow.audio, reason) });
        DecoderSupport::from_raw(code, reason)
    }

    pub fn passthrough_format(&self, format: &AudioFormat) -> Option<PcmFormat> {
        let vtable = &self.factory.vtable;
        let passthrough = vtable.passthrough_format?;
        let format = flow_format(TrackFormat::Audio(format.clone()));
        let mut output = FlowPCMFormat::empty();
        (unsafe { passthrough(vtable.ctx, format.flow.audio, &mut output) } != 0)
            .then(|| unsafe { PcmFormat::from_flow(&output) })
    }

    pub fn make(&self, format: &AudioFormat, output: &PcmFormat) -> Result<TestAudioDecoder, ModuleError> {
        unsafe extern "C" fn write(ctx: *mut c_void, samples: *const f32, count: u64, pts: FlowTime) {
            let write = PcmWrite { samples: unsafe { slice(samples, count) }.to_vec(), pts: MediaTime::from_flow(pts) };
            unsafe { &*ctx.cast::<Mutex<Vec<PcmWrite>>>() }.lock().unwrap_or_else(PoisonError::into_inner).push(write);
        }
        let vtable = &self.factory.vtable;
        let make = vtable.make.expect("the SDK sets make");
        let format = flow_format(TrackFormat::Audio(format.clone()));
        let output = output.flow();
        let configuration = FlowAudioDecoderConfiguration {
            format: format.flow.audio,
            output: &output,
            ..FlowAudioDecoderConfiguration::empty()
        };
        let writes = Box::new(Mutex::new(Vec::new()));
        let sink =
            FlowPCMSink { ctx: ptr::from_ref(&*writes).cast_mut().cast(), write: Some(write), ..FlowPCMSink::empty() };
        let mut decoder = FlowAudioDecoder::empty();
        checked(|error| unsafe { make(vtable.ctx, &configuration, &sink, &mut decoder, error) })?;
        Ok(TestAudioDecoder { decoder: ModuleObject::new(decoder, self.factory.lifetime.clone()), writes })
    }
}

/// A `FlowAudioDecoder` the module made; destroyed when dropped. Records what it writes.
pub struct TestAudioDecoder {
    decoder: Arc<ModuleObject<FlowAudioDecoder>>,
    /// After `decoder`: valid until it is destroyed.
    writes: Box<Mutex<Vec<PcmWrite>>>,
}

impl TestAudioDecoder {
    pub fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError> {
        let vtable = &self.decoder.vtable;
        let decode_packet = vtable.decode.expect("the SDK sets decode");
        decode(packet, |packet, error| unsafe { decode_packet(vtable.ctx, packet, error) })
    }

    pub fn drain(&mut self) -> Result<(), ModuleError> {
        let vtable = &self.decoder.vtable;
        let drain = vtable.drain.expect("the SDK sets drain");
        checked(|error| unsafe { drain(vtable.ctx, error) })
    }

    pub fn flush(&mut self) {
        let vtable = &self.decoder.vtable;
        if let Some(flush) = vtable.flush {
            unsafe { flush(vtable.ctx) };
        }
    }

    /// Writes so far, in order.
    pub fn writes(&self) -> Vec<PcmWrite> {
        self.writes.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }
}

// MARK: Subtitles

/// An event a subtitle decoder added, copied as Flow copies it.
#[derive(Debug, Clone, PartialEq)]
pub enum SubtitleEvent {
    Ass { pts: MediaTime, duration: Option<MediaTime>, line: String },
    Bitmap { pts: MediaTime, duration: Option<MediaTime>, canvas_size: PixelSize, rects: Vec<SubtitleBitmap> },
}

/// A `BitmapRect`, copied.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SubtitleBitmap {
    pub frame: PixelRect,
    pub stride: i32,
    pub pixels: Vec<u8>,
}

/// A `FlowSubtitleDecoderFactory` the module registered.
pub struct TestSubtitleDecoderFactory {
    pub id: String,
    factory: Arc<ModuleObject<FlowSubtitleDecoderFactory>>,
}

decoder_factory!(TestSubtitleDecoderFactory, FlowSubtitleDecoderFactory, SUBTITLE_DECODER, subtitle_decoders);

impl TestSubtitleDecoderFactory {
    pub fn support(&self, format: &SubtitleFormat) -> DecoderSupport {
        let vtable = &self.factory.vtable;
        let support = vtable.support.expect("the SDK sets support");
        let format = flow_format(TrackFormat::Subtitle(format.clone()));
        let (code, reason) = call(|reason| unsafe { support(vtable.ctx, format.flow.subtitle, reason) });
        DecoderSupport::from_raw(code, reason)
    }

    pub fn make(&self, format: &SubtitleFormat) -> Result<TestSubtitleDecoder, ModuleError> {
        let vtable = &self.factory.vtable;
        let make = vtable.make.expect("the SDK sets make");
        let format = flow_format(TrackFormat::Subtitle(format.clone()));
        let mut decoder = FlowSubtitleDecoder::empty();
        checked(|error| unsafe { make(vtable.ctx, format.flow.subtitle, &mut decoder, error) })?;
        let decoder = ModuleObject::new(decoder, self.factory.lifetime.clone());
        let flow = &decoder.vtable;
        let kind = match flow.kind.map(|kind| unsafe { kind(flow.ctx) }) {
            Some(FLOW_SUBTITLE_BITMAP) => SubtitleKind::Bitmap,
            _ => SubtitleKind::Ass,
        };
        let header = flow.ass_header.map(|header| unsafe { string(header(flow.ctx)) });
        let ass_header = header.filter(|header| kind == SubtitleKind::Ass && !header.is_empty());
        Ok(TestSubtitleDecoder { decoder, kind, ass_header })
    }
}

/// A `FlowSubtitleDecoder` the module made; destroyed when dropped.
pub struct TestSubtitleDecoder {
    decoder: Arc<ModuleObject<FlowSubtitleDecoder>>,
    kind: SubtitleKind,
    ass_header: Option<String>,
}

impl TestSubtitleDecoder {
    pub fn kind(&self) -> SubtitleKind {
        self.kind
    }

    /// `None` for bitmap subtitles.
    pub fn ass_header(&self) -> Option<&str> {
        self.ass_header.as_deref()
    }

    /// The events the packet added.
    pub fn decode(&mut self, packet: &Packet) -> Result<Vec<SubtitleEvent>, ModuleError> {
        unsafe extern "C" fn add_ass(ctx: *mut c_void, event: *const FlowASSEvent) {
            let Some(event) = (unsafe { event.as_ref() }) else { return };
            let Some(pts) = MediaTime::from_flow(event.pts) else { return };
            let line = unsafe { string(event.line) };
            let event = SubtitleEvent::Ass { pts, duration: MediaTime::from_flow(event.duration), line };
            unsafe { &mut *ctx.cast::<Vec<SubtitleEvent>>() }.push(event);
        }
        unsafe extern "C" fn add_bitmap(ctx: *mut c_void, event: *const FlowBitmapEvent) {
            let Some(event) = (unsafe { event.as_ref() }) else { return };
            let Some(pts) = MediaTime::from_flow(event.pts) else { return };
            let rects = unsafe { slice(event.rects, event.rect_count) }.iter().filter_map(|rect| {
                let rect = unsafe { rect.as_ref() }?;
                let length = usize::try_from(rect.stride).ok()? * usize::try_from(rect.height).ok()?;
                Some(SubtitleBitmap {
                    frame: PixelRect { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
                    stride: rect.stride,
                    pixels: unsafe { slice(rect.pixels, length) }.to_vec(),
                })
            });
            let canvas_size = PixelSize { width: event.canvas_width, height: event.canvas_height };
            let duration = MediaTime::from_flow(event.duration);
            let event = SubtitleEvent::Bitmap { pts, duration, canvas_size, rects: rects.collect() };
            unsafe { &mut *ctx.cast::<Vec<SubtitleEvent>>() }.push(event);
        }
        let vtable = &self.decoder.vtable;
        let decode_packet = vtable.decode.expect("the SDK sets decode");
        let mut events: Vec<SubtitleEvent> = Vec::new();
        let sink = FlowSubtitleEventSink {
            ctx: ptr::from_mut(&mut events).cast(),
            add_ass: Some(add_ass),
            add_bitmap: Some(add_bitmap),
            ..FlowSubtitleEventSink::empty()
        };
        decode(packet, |packet, error| unsafe { decode_packet(vtable.ctx, packet, &sink, error) })?;
        Ok(events)
    }

    pub fn flush(&mut self) {
        let vtable = &self.decoder.vtable;
        if let Some(flush) = vtable.flush {
            unsafe { flush(vtable.ctx) };
        }
    }
}
