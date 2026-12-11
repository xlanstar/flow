use crate::abi::{AbiStruct, flow_str};
use crate::audio::{AudioDecoderFactory, audio_decoder_factory_vtable};
use crate::demuxer::{DemuxerFactory, demuxer_factory_vtable};
use crate::error::{ErrorCode, ModuleError};
use crate::host::{Capability, ModuleHost};
use crate::node::{Metal4SamplerNode, Metal4ShaderNode, pass_display_node, pass_sampler_node};
use crate::node_type::{NodeType, node_type_vtable, parameters_json};
use crate::property::PropertyDescriptor;
use crate::source::{MediaSourceFactory, media_source_factory_vtable};
use crate::subtitle::{SubtitleDecoderFactory, subtitle_decoder_factory_vtable};
use crate::video::{VideoDecoderFactory, video_decoder_factory_vtable};
use flow_module_sdk_sys::*;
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
    /// The module's `USES`.
    uses: &'static [Capability],
}

impl ComponentRegistry {
    /// # Safety
    /// `registry` is valid during the call; what it points to, for the life of the process.
    pub(crate) unsafe fn new(
        registry: *const FlowComponentRegistry,
        host: ModuleHost,
        uses: &'static [Capability],
    ) -> Self {
        Self { vtable: unsafe { FlowComponentRegistry::read(registry) }, host, uses }
    }

    pub fn register_media_source(&self, factory: impl MediaSourceFactory) -> Result<(), ModuleError> {
        let id = factory.id().to_owned();
        let schemes: Vec<String> = factory.schemes().iter().map(|scheme| (*scheme).to_owned()).collect();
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

    /// Needs `Capability::DISPLAY_NODE` and `DISPLAY_NODE_METAL4`. Flow keeps the node until the module is deactivated,
    /// every pipeline that ran it is released, and the GPU finished every frame that ran it.
    pub fn register_display_node<N: Metal4ShaderNode>(&self, node: N) -> Result<(), ModuleError> {
        let Some(register) = self.vtable.register_display_node else {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow cannot register this kind of component"));
        };
        pass_display_node(node, self.host, self.passes_state(), Vec::new(), |id, node, error| {
            let info = FlowComponentInfo { id, ..FlowComponentInfo::empty() };
            unsafe { register(self.vtable.ctx, &info, node, error) }
        })
    }

    /// Needs `Capability::DISPLAY_NODE` and `DISPLAY_SAMPLER_METAL4`; kept as a node of `register_display_node`.
    pub fn register_sampler_node<N: Metal4SamplerNode>(&self, node: N) -> Result<(), ModuleError> {
        let Some(register) = self.vtable.register_display_node else {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow cannot register this kind of component"));
        };
        pass_sampler_node(node, self.host, self.passes_state(), Vec::new(), |id, node, error| {
            let info = FlowComponentInfo { id, ..FlowComponentInfo::empty() };
            unsafe { register(self.vtable.ctx, &info, node, error) }
        })
    }

    /// Needs `Capability::NODE_TYPE`, and `FRAME_NODE` for `NodeGraph::Frame`. Fails with `ErrorCode::FAILED` if Flow
    /// refuses its parameters, e.g. two of one name, and with `ErrorCode::DUPLICATE` if a type of the id is registered.
    pub fn register_node_type(&self, node_type: impl NodeType) -> Result<(), ModuleError> {
        let (id, title, parameters) = (node_type.id().to_owned(), node_type.title().to_owned(), node_type.parameters());
        let parameters = parameters_json(&parameters);
        let vtable = FlowNodeType {
            title: flow_str(&title),
            parameters: flow_str(&parameters),
            ..node_type_vtable(node_type, self.host, self.passes_state())
        };
        self.register(self.vtable.register_node_type, vtable, &id, &[])
    }

    /// Needs `Capability::VOCABULARY_PROPERTY`; fails with `ErrorCode::DUPLICATE` if a property of the name exists.
    pub fn register_property(&self, property: PropertyDescriptor) -> Result<(), ModuleError> {
        let Some(register) = self.vtable.register_property else {
            return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, "Flow cannot register properties"));
        };
        let json = property.abi_json();
        self.host.check(|error| unsafe { register(self.vtable.ctx, flow_str(&json), error) })
    }

    /// Both sides list `Capability::DISPLAY_NODE_STATE`.
    fn passes_state(&self) -> bool {
        let state = Capability::DISPLAY_NODE_STATE;
        self.uses.contains(&state) && self.host.capabilities().any(|capability| capability == state)
    }

    /// Passes `component` to Flow, which copies it and destroys it once unused; on an error the module keeps it, so it
    /// is destroyed here.
    fn register<V: ComponentVTable>(
        &self,
        function: Option<unsafe extern "C" fn(*mut c_void, *const FlowComponentInfo, *const V, *mut FlowError) -> i32>,
        component: V,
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
                self.host.check(|error| unsafe { register(self.vtable.ctx, &info, &component, error) })
            }
        };
        if result.is_err() {
            component.destroy();
        }
        result
    }
}

/// A vtable this side made: a factory's, a node's, or, for `testing::TestHost`, an object's.
pub(crate) trait ComponentVTable {
    fn destroy(&self);
}

macro_rules! component_vtables {
    ($($name:ident),*) => {
        $(impl ComponentVTable for $name {
            fn destroy(&self) {
                if let Some(destroy) = self.destroy {
                    unsafe { destroy(self.ctx) };
                }
            }
        })*
    };
}

component_vtables!(
    FlowMediaSourceFactory,
    FlowDemuxerFactory,
    FlowVideoDecoderFactory,
    FlowAudioDecoderFactory,
    FlowSubtitleDecoderFactory,
    FlowDisplayNode,
    FlowFrameNode,
    FlowNodeType,
    FlowMediaSource,
    FlowDemuxer,
    FlowVideoDecoder,
    FlowAudioDecoder,
    FlowSubtitleDecoder
);
