use crate::abi::{AbiStruct, drop_context, flow_str, guard, into_context, report};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{AudioFormat, DecoderSupport, MediaTime, PcmFormat};
use crate::packet::Packet;
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::sync::Mutex;

/// Where an audio decoder writes PCM, from Flow: the PCM ring. Valid while the decoder lives: keep it only in the
/// decoder, as using it afterwards is undefined behavior the type does not prevent.
pub struct PcmSink(FlowPCMSink);

// Flow's ring takes writes from the decode thread the decoder runs on.
unsafe impl Send for PcmSink {}

impl PcmSink {
    /// Audio decode thread, only inside `decode` or `drain`: interleaved frames in the output `PcmFormat`; `pts` is the
    /// media time of the first frame, `None` to continue right after the previous write.
    pub fn write(&self, samples: &[f32], pts: Option<MediaTime>) {
        if let Some(write) = self.0.write {
            unsafe { write(self.0.ctx, samples.as_ptr(), samples.len() as u64, MediaTime::flow(pts)) };
        }
    }
}

/// Makes audio decoders for the formats it supports.
pub trait AudioDecoderFactory: Send + Sync + 'static {
    type Product: AudioDecoder;
    fn id(&self) -> &str;
    fn support(&self, format: &AudioFormat) -> DecoderSupport;
    /// Control plane. Decoded audio is resampled to `output` and written to `sink`; with `output.passthrough` set (a
    /// format from `passthrough_format`), the packets are written as IEC 61937 bursts in it instead. Fail to fall back
    /// to the next factory. Keep `sink` only in the decoder.
    fn make(&self, format: AudioFormat, output: PcmFormat, sink: PcmSink) -> Result<Self::Product, ModuleError>;
    /// Control plane. The format of `format`'s IEC 61937 bursts if `make` packs them for passthrough; `None` by default.
    fn passthrough_format(&self, _format: &AudioFormat) -> Option<PcmFormat> {
        None
    }
}

/// Every method runs on Flow's Audio decode thread, one at a time. Applies the packet's trim and discardable flag to the
/// output.
pub trait AudioDecoder: Send + 'static {
    /// Writes the PCM to the sink before returning. Fail only when decoding cannot go on.
    fn decode(&mut self, packet: &Packet) -> Result<(), ModuleError>;
    /// At end of stream: writes buffered samples (decoder delay, resampler tail).
    fn drain(&mut self) -> Result<(), ModuleError>;
    /// Drops buffered samples and state; keeps resources.
    fn flush(&mut self);
}

// MARK: Bridges

struct AudioDecoderBridge<D> {
    decoder: D,
    host: ModuleHost,
}

fn audio_decoder_vtable<D: AudioDecoder>(decoder: D, host: ModuleHost) -> FlowAudioDecoder {
    unsafe extern "C" fn decode<D: AudioDecoder>(
        ctx: *mut c_void,
        packet: *const FlowPacket,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &mut *ctx.cast::<AudioDecoderBridge<D>>() };
        report(&bridge.host, error, || {
            if packet.is_null() {
                return Err(ModuleError::failed("no packet"));
            }
            bridge.decoder.decode(&unsafe { Packet::borrowing(packet, bridge.host) })?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn drain<D: AudioDecoder>(ctx: *mut c_void, error: *mut FlowError) -> i32 {
        let bridge = unsafe { &mut *ctx.cast::<AudioDecoderBridge<D>>() };
        report(&bridge.host, error, || bridge.decoder.drain().map(|()| FLOW_OK))
    }
    unsafe extern "C" fn flush<D: AudioDecoder>(ctx: *mut c_void) {
        guard((), || unsafe { &mut *ctx.cast::<AudioDecoderBridge<D>>() }.decoder.flush());
    }
    FlowAudioDecoder {
        ctx: into_context(AudioDecoderBridge { decoder, host }),
        decode: Some(decode::<D>),
        drain: Some(drain::<D>),
        flush: Some(flush::<D>),
        destroy: Some(drop_context::<AudioDecoderBridge<D>>),
        ..FlowAudioDecoder::empty()
    }
}

struct AudioDecoderFactoryBridge<F> {
    factory: F,
    host: ModuleHost,
    /// The passthrough names `passthrough_format` returned, which stay valid until `destroy`.
    passthrough_names: Mutex<Vec<Box<str>>>,
}

pub(crate) fn audio_decoder_factory_vtable<F: AudioDecoderFactory>(
    factory: F,
    host: ModuleHost,
) -> FlowAudioDecoderFactory {
    unsafe extern "C" fn support<F: AudioDecoderFactory>(
        ctx: *mut c_void,
        format: *const FlowAudioFormat,
        reason: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<AudioDecoderFactoryBridge<F>>() };
        if format.is_null() {
            return FLOW_SUPPORT_NONE;
        }
        guard(FLOW_SUPPORT_NONE, || {
            bridge.factory.support(&unsafe { AudioFormat::from_flow(format) }).report(reason, &bridge.host)
        })
    }
    unsafe extern "C" fn make<F: AudioDecoderFactory>(
        ctx: *mut c_void,
        configuration: *const FlowAudioDecoderConfiguration,
        sink: *const FlowPCMSink,
        decoder: *mut FlowAudioDecoder,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { &*ctx.cast::<AudioDecoderFactoryBridge<F>>() };
        report(&bridge.host, error, || {
            if configuration.is_null() || sink.is_null() || decoder.is_null() {
                return Err(ModuleError::failed("no configuration, sink, or decoder"));
            }
            let flow = unsafe { FlowAudioDecoderConfiguration::read(configuration) };
            if flow.format.is_null() || flow.output.is_null() {
                return Err(ModuleError::failed("no format or output"));
            }
            let format = unsafe { AudioFormat::from_flow(flow.format) };
            let output = unsafe { PcmFormat::from_flow(flow.output) };
            let made = bridge.factory.make(format, output, PcmSink(unsafe { FlowPCMSink::read(sink) }))?;
            unsafe { audio_decoder_vtable(made, bridge.host).write(decoder) };
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn passthrough_format<F: AudioDecoderFactory>(
        ctx: *mut c_void,
        format: *const FlowAudioFormat,
        output: *mut FlowPCMFormat,
    ) -> u8 {
        let bridge = unsafe { &*ctx.cast::<AudioDecoderFactoryBridge<F>>() };
        if format.is_null() || output.is_null() {
            return 0;
        }
        guard(0, || {
            let Some(pcm) = bridge.factory.passthrough_format(&unsafe { AudioFormat::from_flow(format) }) else {
                return 0;
            };
            let mut names = bridge.passthrough_names.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            let passthrough = pcm.passthrough.as_deref().map_or_else(FlowStr::default, |name| {
                if let Some(kept) = names.iter().find(|kept| ***kept == *name) {
                    return flow_str(kept);
                }
                names.push(name.into());
                flow_str(names.last().expect("just pushed"))
            });
            let flow = FlowPCMFormat { passthrough, ..PcmFormat { passthrough: None, ..pcm }.flow() };
            unsafe { flow.write(output) };
            1
        })
    }
    FlowAudioDecoderFactory {
        ctx: into_context(AudioDecoderFactoryBridge { factory, host, passthrough_names: Mutex::new(Vec::new()) }),
        support: Some(support::<F>),
        make: Some(make::<F>),
        passthrough_format: Some(passthrough_format::<F>),
        destroy: Some(drop_context::<AudioDecoderFactoryBridge<F>>),
        ..FlowAudioDecoderFactory::empty()
    }
}
