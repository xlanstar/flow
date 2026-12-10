use crate::abi::{AbiStruct, drop_context, flow_str, guard, into_context, report};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{DecoderSupport, MediaTime, PixelRect, PixelSize, SubtitleFormat, data_pointer};
use crate::packet::Packet;
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::ptr;

/// What a subtitle decoder emits, and so which renderer draws it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubtitleKind {
    /// `AssEvent`s; text subtitles are all converted to ASS.
    Ass,
    /// `BitmapEvent`s.
    Bitmap,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AssEvent<'a> {
    pub pts: MediaTime,
    /// `None`: until the next event.
    pub duration: Option<MediaTime>,
    /// Matroska event line `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`.
    pub line: &'a str,
}

/// One bitmap of a `BitmapEvent`: premultiplied BGRA rows of `stride` bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct BitmapRect<'a> {
    pub frame: PixelRect,
    pub stride: i32,
    pub pixels: &'a [u8],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct BitmapEvent<'a> {
    pub pts: MediaTime,
    /// `None`: until the next event (always for PGS).
    pub duration: Option<MediaTime>,
    /// Coordinate space of `rects`.
    pub canvas_size: PixelSize,
    /// Empty clears the screen.
    pub rects: &'a [BitmapRect<'a>],
}

/// Where `SubtitleDecoder::decode` adds events, from Flow, which copies them. Valid during the call.
pub struct SubtitleEventSink(FlowSubtitleEventSink);

impl SubtitleEventSink {
    pub fn add_ass(&self, event: &AssEvent<'_>) {
        let flow = FlowASSEvent {
            pts: MediaTime::flow(Some(event.pts)),
            duration: MediaTime::flow(event.duration),
            line: flow_str(event.line),
            ..FlowASSEvent::empty()
        };
        if let Some(add) = self.0.add_ass {
            unsafe { add(self.0.ctx, &flow) };
        }
    }

    pub fn add_bitmap(&self, event: &BitmapEvent<'_>) {
        let rects: Vec<FlowBitmapRect> = event
            .rects
            .iter()
            .map(|rect| FlowBitmapRect {
                x: rect.frame.x,
                y: rect.frame.y,
                width: rect.frame.width,
                height: rect.frame.height,
                stride: rect.stride,
                pixels: data_pointer(rect.pixels),
                ..FlowBitmapRect::empty()
            })
            .collect();
        let pointers: Vec<*const FlowBitmapRect> = rects.iter().map(ptr::from_ref).collect();
        let flow = FlowBitmapEvent {
            pts: MediaTime::flow(Some(event.pts)),
            duration: MediaTime::flow(event.duration),
            canvas_width: event.canvas_size.width,
            canvas_height: event.canvas_size.height,
            rects: if pointers.is_empty() { ptr::null() } else { pointers.as_ptr() },
            rect_count: pointers.len() as u32,
            ..FlowBitmapEvent::empty()
        };
        if let Some(add) = self.0.add_bitmap {
            unsafe { add(self.0.ctx, &flow) };
        }
    }
}

/// Makes subtitle decoders for the formats it supports.
pub trait SubtitleDecoderFactory: Send + Sync + 'static {
    type Product: SubtitleDecoder;
    fn id(&self) -> &str;
    fn support(&self, format: &SubtitleFormat) -> DecoderSupport;
    /// Control plane. Fail to fall back to the next factory.
    fn make(&self, format: SubtitleFormat) -> Result<Self::Product, ModuleError>;
}

/// Every method runs on Flow's Subtitle thread, one at a time.
pub trait SubtitleDecoder: Send + 'static {
    /// Read once, after `make`; picks the renderer.
    fn kind(&self) -> SubtitleKind;
    /// Read once, after `make`: styles and script info of a text track; `None` for bitmap subtitles.
    fn ass_header(&self) -> Option<String>;
    /// Adds the packet's events, possibly none. Fail only when decoding cannot go on; Flow then turns the track off.
    fn decode(&mut self, packet: &Packet, events: &SubtitleEventSink) -> Result<(), ModuleError>;
    /// Drops pending state (seek); keeps resources.
    fn flush(&mut self);
}

// MARK: Bridges

/// A subtitle decoder, with its stable kind and header read once.
struct SubtitleDecoderBridge<D> {
    decoder: D,
    kind: SubtitleKind,
    ass_header: String,
    host: ModuleHost,
}

fn subtitle_decoder_vtable<D: SubtitleDecoder>(decoder: D, host: ModuleHost) -> FlowSubtitleDecoder {
    unsafe extern "C" fn kind<D: SubtitleDecoder>(ctx: *mut c_void) -> i32 {
        match unsafe { &(*ctx.cast::<SubtitleDecoderBridge<D>>()).kind } {
            SubtitleKind::Ass => FLOW_SUBTITLE_ASS,
            SubtitleKind::Bitmap => FLOW_SUBTITLE_BITMAP,
        }
    }
    unsafe extern "C" fn ass_header<D: SubtitleDecoder>(ctx: *mut c_void) -> FlowStr {
        flow_str(unsafe { &(*ctx.cast::<SubtitleDecoderBridge<D>>()).ass_header })
    }
    unsafe extern "C" fn decode<D: SubtitleDecoder>(
        ctx: *mut c_void,
        packet: *const FlowPacket,
        events: *const FlowSubtitleEventSink,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &mut *ctx.cast::<SubtitleDecoderBridge<D>>() };
        report(&bridge.host, error, || {
            if packet.is_null() || events.is_null() {
                return Err(ModuleError::failed("no packet or event sink"));
            }
            let events = SubtitleEventSink(unsafe { FlowSubtitleEventSink::read(events) });
            bridge.decoder.decode(&unsafe { Packet::borrowing(packet, bridge.host) }, &events)?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn flush<D: SubtitleDecoder>(ctx: *mut c_void) {
        guard((), || unsafe { &mut *ctx.cast::<SubtitleDecoderBridge<D>>() }.decoder.flush());
    }
    let kind_value = decoder.kind();
    let header = decoder.ass_header().unwrap_or_default();
    FlowSubtitleDecoder {
        ctx: into_context(SubtitleDecoderBridge { decoder, kind: kind_value, ass_header: header, host }),
        kind: Some(kind::<D>),
        ass_header: Some(ass_header::<D>),
        decode: Some(decode::<D>),
        flush: Some(flush::<D>),
        destroy: Some(drop_context::<SubtitleDecoderBridge<D>>),
        ..FlowSubtitleDecoder::empty()
    }
}

struct SubtitleDecoderFactoryBridge<F> {
    factory: F,
    host: ModuleHost,
}

pub(crate) fn subtitle_decoder_factory_vtable<F: SubtitleDecoderFactory>(
    factory: F,
    host: ModuleHost,
) -> FlowSubtitleDecoderFactory {
    unsafe extern "C" fn support<F: SubtitleDecoderFactory>(
        ctx: *mut c_void,
        format: *const FlowSubtitleFormat,
        reason: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<SubtitleDecoderFactoryBridge<F>>() };
        if format.is_null() {
            return FLOW_SUPPORT_NONE;
        }
        guard(FLOW_SUPPORT_NONE, || {
            bridge.factory.support(&unsafe { SubtitleFormat::from_flow(format) }).report(reason, &bridge.host)
        })
    }
    unsafe extern "C" fn make<F: SubtitleDecoderFactory>(
        ctx: *mut c_void,
        format: *const FlowSubtitleFormat,
        decoder: *mut FlowSubtitleDecoder,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<SubtitleDecoderFactoryBridge<F>>() };
        report(&bridge.host, error, || {
            if format.is_null() || decoder.is_null() {
                return Err(ModuleError::failed("no format or decoder"));
            }
            let made = bridge.factory.make(unsafe { SubtitleFormat::from_flow(format) })?;
            unsafe { subtitle_decoder_vtable(made, bridge.host).write(decoder) };
            Ok(FLOW_OK)
        })
    }
    FlowSubtitleDecoderFactory {
        ctx: into_context(SubtitleDecoderFactoryBridge { factory, host }),
        support: Some(support::<F>),
        make: Some(make::<F>),
        destroy: Some(drop_context::<SubtitleDecoderFactoryBridge<F>>),
        ..FlowSubtitleDecoderFactory::empty()
    }
}
