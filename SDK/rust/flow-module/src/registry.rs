use crate::abi::{AbiStruct, flow_str};
use crate::audio::{AudioDecoderFactory, audio_decoder_factory_vtable};
use crate::demuxer::{DemuxerFactory, demuxer_factory_vtable};
use crate::error::{ErrorCode, ModuleError};
use crate::host::ModuleHost;
use crate::source::{MediaSourceFactory, media_source_factory_vtable};
use crate::subtitle::{SubtitleDecoderFactory, subtitle_decoder_factory_vtable};
use crate::video::{VideoDecoderFactory, video_decoder_factory_vtable};
use flow_module_sys::*;
use std::ffi::c_void;
use std::ptr;

/// Registers the module's components with Flow (`FlowComponentRegistry`). Main thread, from `activate` until
/// `deactivate`; afterwards it fails with `ErrorCode::REVOKED`. A component of a capability Flow or the module's `USES`
/// lacks fails with `ErrorCode::INCOMPATIBLE`, and one whose id does not start with `ModuleHost::module_id` and a dot
/// fails. Not `Send`: keep it on the main thread.
#[derive(Clone)]
pub struct ComponentRegistry {
    vtable: FlowComponentRegistry,
    host: ModuleHost,
}

impl ComponentRegistry {
    /// # Safety
    /// `registry` is valid during the call; what it points to, for the life of the process.
    pub(crate) unsafe fn new(registry: *const FlowComponentRegistry, host: ModuleHost) -> Self {
        Self { vtable: unsafe { FlowComponentRegistry::read(registry) }, host }
    }

    pub fn register_media_source(&self, factory: impl MediaSourceFactory) -> Result<(), ModuleError> {
        let (id, schemes) = (factory.id().to_owned(), factory.schemes());
        self.register(self.vtable.register_media_source, media_source_factory_vtable(factory, self.host), &id, &schemes)
    }

    pub fn register_demuxer(&self, factory: impl DemuxerFactory) -> Result<(), ModuleError> {
        let id = factory.id().to_owned();
        self.register(self.vtable.register_demuxer, demuxer_factory_vtable(factory, self.host), &id, &[])
    }

    pub fn register_video_decoder(&self, factory: impl VideoDecoderFactory) -> Result<(), ModuleError> {
        let id = factory.id().to_owned();
        self.register(self.vtable.register_video_decoder, video_decoder_factory_vtable(factory, self.host), &id, &[])
    }

    pub fn register_audio_decoder(&self, factory: impl AudioDecoderFactory) -> Result<(), ModuleError> {
        let id = factory.id().to_owned();
        self.register(self.vtable.register_audio_decoder, audio_decoder_factory_vtable(factory, self.host), &id, &[])
    }

    pub fn register_subtitle_decoder(&self, factory: impl SubtitleDecoderFactory) -> Result<(), ModuleError> {
        let id = factory.id().to_owned();
        self.register(
            self.vtable.register_subtitle_decoder,
            subtitle_decoder_factory_vtable(factory, self.host),
            &id,
            &[],
        )
    }

    /// Passes `factory` to Flow, which copies it and destroys it once unused; on an error the module keeps it, so it
    /// is destroyed here.
    fn register<V: FactoryVTable>(
        &self,
        function: Option<unsafe extern "C" fn(*mut c_void, *const FlowComponentInfo, *const V, *mut FlowError) -> i32>,
        factory: V,
        id: &str,
        schemes: &[String],
    ) -> Result<(), ModuleError> {
        let result = match function {
            None => Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow cannot register this kind of component")),
            Some(register) => {
                let names: Vec<FlowStr> = schemes.iter().map(|scheme| flow_str(scheme)).collect();
                let info = FlowComponentInfo {
                    id: flow_str(id),
                    schemes: if names.is_empty() { ptr::null() } else { names.as_ptr() },
                    scheme_count: names.len() as u32,
                    ..FlowComponentInfo::empty()
                };
                self.host.check(|error| unsafe { register(self.vtable.ctx, &info, &factory, error) })
            }
        };
        if result.is_err() {
            factory.destroy();
        }
        result
    }
}

/// A factory vtable this side made.
trait FactoryVTable {
    fn destroy(&self);
}

macro_rules! factory_vtables {
    ($($name:ident),*) => {
        $(impl FactoryVTable for $name {
            fn destroy(&self) {
                if let Some(destroy) = self.destroy {
                    unsafe { destroy(self.ctx) };
                }
            }
        })*
    };
}

factory_vtables!(
    FlowMediaSourceFactory,
    FlowDemuxerFactory,
    FlowVideoDecoderFactory,
    FlowAudioDecoderFactory,
    FlowSubtitleDecoderFactory
);
