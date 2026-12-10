use crate::abi::{AbiStruct, drop_context, flow_str, guard, into_context, report};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{AudioFormat, DecoderSupport, MediaTime, PcmFormat};
use crate::packet::Packet;
use flow_module_sdk_sys::*;
use std::ffi::c_void;
use std::sync::Mutex;

/// Where an audio decoder writes PCM, from Flow: the PCM ring, lent to `AudioDecoder::decode` and `drain`.
pub struct PcmSink(FlowPCMSink);

impl PcmSink {
    /// Interleaved frames in the output `PcmFormat`; `pts` is the media time of the first frame, `None` to continue
    /// right after the previous write.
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
    /// Control plane. The decoder resamples decoded audio to `output`; with `output.passthrough` set (a format from
    /// `passthrough_format`), it writes the packets as IEC 61937 bursts in it instead. Fail to fall back to the next
    /// factory.
    fn make(&self, format: AudioFormat, output: PcmFormat) -> Result<Self::Product, ModuleError>;
    /// Control plane. The format of `format`'s IEC 61937 bursts if `make` packs them for passthrough; `None` by default.
    fn passthrough_format(&self, _format: &AudioFormat) -> Option<PcmFormat> {
        None
    }
}

/// Every method runs on Flow's Audio decode thread, one at a time. Applies the packet's trim and discardable flag to the
/// output.
pub trait AudioDecoder: Send + 'static {
    /// Writes the packet's PCM to `pcm`. Fail only when decoding cannot go on.
    fn decode(&mut self, packet: &Packet, pcm: &PcmSink) -> Result<(), ModuleError>;
    /// At end of stream: writes buffered samples (decoder delay, resampler tail) to `pcm`.
    fn drain(&mut self, pcm: &PcmSink) -> Result<(), ModuleError>;
    /// Drops buffered samples and state; keeps resources.
    fn flush(&mut self);
}

// MARK: Bridges

struct AudioDecoderBridge<D> {
    decoder: D,
    pcm: PcmSink,
    host: ModuleHost,
}

fn audio_decoder_vtable<D: AudioDecoder>(decoder: D, pcm: PcmSink, host: ModuleHost) -> FlowAudioDecoder {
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
            bridge.decoder.decode(&unsafe { Packet::borrowing(packet, bridge.host) }, &bridge.pcm)?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn drain<D: AudioDecoder>(ctx: *mut c_void, error: *mut FlowError) -> i32 {
        let bridge = unsafe { &mut *ctx.cast::<AudioDecoderBridge<D>>() };
        report(&bridge.host, error, || bridge.decoder.drain(&bridge.pcm).map(|()| FLOW_OK))
    }
    unsafe extern "C" fn flush<D: AudioDecoder>(ctx: *mut c_void) {
        guard((), || unsafe { &mut *ctx.cast::<AudioDecoderBridge<D>>() }.decoder.flush());
    }
    FlowAudioDecoder {
        ctx: into_context(AudioDecoderBridge { decoder, pcm, host }),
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
            let made = bridge.factory.make(format, output)?;
            let pcm = PcmSink(unsafe { FlowPCMSink::read(sink) });
            unsafe { audio_decoder_vtable(made, pcm, bridge.host).write(decoder) };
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::tests::module_host;
    use std::mem::offset_of;

    struct Eac3;

    impl AudioDecoderFactory for Eac3 {
        type Product = Silent;

        fn id(&self) -> &str {
            "com.example.test.audio"
        }

        fn support(&self, format: &AudioFormat) -> DecoderSupport {
            DecoderSupport::None(format!("block align {:?}", format.block_align))
        }

        fn make(&self, _format: AudioFormat, _output: PcmFormat) -> Result<Silent, ModuleError> {
            Ok(Silent)
        }

        fn passthrough_format(&self, _format: &AudioFormat) -> Option<PcmFormat> {
            Some(PcmFormat { sample_rate: 192_000, channel_count: 2, passthrough: Some("eac3".into()) })
        }
    }

    struct Silent;

    impl AudioDecoder for Silent {
        fn decode(&mut self, _packet: &Packet, _pcm: &PcmSink) -> Result<(), ModuleError> {
            Ok(())
        }

        fn drain(&mut self, _pcm: &PcmSink) -> Result<(), ModuleError> {
            Ok(())
        }

        fn flush(&mut self) {}
    }

    /// A format written against a header without `block_align` reads it as absent; a passthrough name stays valid
    /// after the call.
    #[test]
    fn older_structs_read_as_zero_past_their_size() {
        let host = module_host();
        let factory = audio_decoder_factory_vtable(Eac3, host);
        let format = FlowAudioFormat {
            size: offset_of!(FlowAudioFormat, block_align) as u32,
            codec: flow_str("eac3"),
            block_align: 8,
            ..FlowAudioFormat::empty()
        };
        let mut reason = FlowError::empty();
        assert_eq!(unsafe { factory.support.unwrap()(factory.ctx, &format, &mut reason) }, FLOW_SUPPORT_NONE);
        assert_eq!(host.take_message(&mut reason), "block align None");
        let mut output = FlowPCMFormat::empty();
        assert_eq!(unsafe { factory.passthrough_format.unwrap()(factory.ctx, &format, &mut output) }, 1);
        assert_eq!(unsafe { PcmFormat::from_flow(&output) }.passthrough.as_deref(), Some("eac3"));
        unsafe { factory.destroy.unwrap()(factory.ctx) };
    }
}
