//! Rust SDK of Flow's third-party modules: traits over `flow_module.h` (re-exported raw as `sys`), named after the Swift
//! SDK's (`FlowModuleSDK`). A module implements `FlowModule`, exports it with `flow_module!`, and registers factories of
//! media sources, demuxers, and video, audio, and subtitle decoders, Display Graph nodes, node types of either graph, and
//! properties in `FlowModule::activate`.
//!
//! - Threads: each trait method keeps the thread rules of the function it bridges, which its bounds reflect: factories,
//!   media sources, and nodes are `Send + Sync`, and the objects factories make `Send`, each called on one thread at a
//!   time.
//! - Metal: nodes take and give Metal objects as `objc2-metal`'s types, borrowed as flow_module.h passes them; the crate
//!   re-exports `objc2`, `objc2_foundation`, and `objc2_metal` with the features a compute node uses
//!   (`Metal4ComputeKernel`, `ModuleHost::make_shader_library`). Depend on `objc2-metal` 0.3.2 or later yourself only
//!   for other features.
//! - Validity: what Flow passes a demuxer or decoder (its `HostMediaSource`, `MediaOpener`, `FrameSink`) stays valid
//!   while it lives and fails or does nothing afterwards; `PcmSink` is lent to each call. Sources a `MediaOpener`
//!   opened stay valid until dropped.
//! - Panics: every callback stops a panic at the boundary; one that returns a code fails with `ErrorCode::FAILED`. Build
//!   with `panic = "unwind"` (the default), never `"abort"`.
//! - Ownership: CF objects follow CF rules (`PixelBuffer`); references Flow counts (`HostReference`) retain when cloned
//!   and release when dropped.
//! - Tests: the feature `testing` adds `testing::TestHost`, a fake Flow.
//!
//! ```no_run
//! use flow_module_sdk::*;
//!
//! struct Hello;
//!
//! impl FlowModule for Hello {
//!     fn new(host: ModuleHost) -> Result<Self, ModuleError> {
//!         host.log(LogLevel::Info, "hello");
//!         Ok(Hello)
//!     }
//!
//!     fn activate(&mut self, _components: &ComponentRegistry) -> Result<(), ModuleError> {
//!         Ok(())
//!     }
//! }
//!
//! flow_module!(Hello);
//! ```

mod abi;
mod audio;
mod demuxer;
mod error;
mod frame;
mod host;
mod kernel;
mod media;
mod module;
mod node;
mod node_json;
mod node_type;
mod packet;
mod property;
mod registry;
mod source;
mod subtitle;
#[cfg(feature = "testing")]
pub mod testing;
mod video;

pub use audio::{AudioDecoder, AudioDecoderFactory, PcmSink};
pub use demuxer::{Canceller, Demuxer, DemuxerFactory};
pub use error::{ErrorCode, ModuleError};
pub use flow_module_sdk_sys as sys;
pub use frame::{FilterNode, FrameWindow, Metal4FilterNode, Metal4FramePass, Metal4WindowFrame, StreamSpec};
pub use host::{Capability, HostReference, LogLevel, ModuleHost, SharedBytes};
pub use kernel::{Metal4ComputeKernel, Metal4KernelTable, Metal4NodeObject, ThreadSafeMetal};
pub use media::{
    Attachment, AudioFormat, ChromaFormat, ColorInfo, ColorRange, DecoderSupport, FrameGeometry, HdrMetadata,
    MediaTime, PcmFormat, PixelBuffer, PixelRect, PixelSize, ProbeScore, Rational, SeekMode, SubtitleFormat, Track,
    TrackFormat, VideoFormat, VideoPixelFormat,
};
pub use module::{FlowModule, entry};
pub use node::{
    EntryNode, Hook, Metal4NodeBindings, Metal4NodePass, Metal4NodeTexture, Metal4SamplerFunction, Metal4SamplerNode,
    Metal4SamplerPass, Metal4ShaderNode, NodeColorSpace, NodeContext, NodeDescriptor, NodeSpec, NodeTextures,
    PropertyValue, ScratchTexture, ShaderNode, TextureFormat, VideoPlane,
};
pub use node_type::{NodeArguments, NodeGraph, NodeParameter, NodeParameterKind, NodeType};
pub use packet::{Packet, SampleTrim};
pub use property::{PropertyDescriptor, PropertyKind};
pub use registry::ComponentRegistry;
pub use source::{HostMediaSource, MediaOpener, MediaSource, MediaSourceFactory};
pub use subtitle::{
    AssEvent, BitmapEvent, BitmapRect, SubtitleDecoder, SubtitleDecoderFactory, SubtitleEventSink, SubtitleKind,
};
pub use video::{
    FrameSink, MAX_OUTPUT_DELAY, VideoDecoder, VideoDecoderConfiguration, VideoDecoderFactory, VideoFrame,
};
pub use {objc2, objc2_foundation, objc2_metal};
