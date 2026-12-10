//! Rust SDK of Flow's third-party modules: traits over `flow_module.h` (re-exported raw as `sys`), named after the Swift
//! SDK's (`FlowModuleSDK`). A module implements `FlowModule`, exports it with `flow_module!`, and registers factories of
//! media sources, demuxers, and video, audio, and subtitle decoders, and Display Graph nodes, in `FlowModule::activate`.
//!
//! - Threads: each trait method keeps the thread rules of the function it bridges, which its bounds reflect: factories,
//!   media sources, and nodes are `Send + Sync`, and the objects factories make `Send`, each called on one thread at a
//!   time.
//! - Metal: nodes take and give Metal objects as `objc2-metal`'s types, borrowed as flow_module.h passes them; the crate
//!   re-exports `objc2` and `objc2_metal` with only the features it uses, so a node that calls Metal depends on
//!   `objc2-metal` 0.3.2 or later itself with the features it needs.
//! - Panics: every callback stops a panic at the boundary; one that returns a code fails with `ErrorCode::FAILED`. Build
//!   with `panic = "unwind"` (the default).
//! - Ownership: CF objects follow CF rules (`PixelBuffer`); references Flow counts (`HostReference`) retain when cloned
//!   and release when dropped.
//!
//! ```no_run
//! use flow_module_sdk::*;
//!
//! struct Hello;
//!
//! impl FlowModule for Hello {
//!     const USES: &'static [Capability] = &[Capability::MEDIA_SOURCE];
//!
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
mod host;
mod media;
mod module;
mod node;
mod node_json;
mod packet;
mod registry;
mod source;
mod subtitle;
mod video;

pub use audio::{AudioDecoder, AudioDecoderFactory, PcmSink};
pub use demuxer::{Canceller, Demuxer, DemuxerFactory};
pub use error::{ErrorCode, ModuleError};
pub use flow_module_sdk_sys as sys;
pub use host::{Capability, HostReference, LogLevel, ModuleHost, SharedBytes};
pub use media::{
    Attachment, AudioFormat, ChromaFormat, ColorInfo, ColorRange, DecoderSupport, FrameGeometry, HdrMetadata,
    MediaTime, PcmFormat, PixelBuffer, PixelRect, PixelSize, ProbeScore, Rational, SeekMode, SubtitleFormat, Track,
    TrackFormat, VideoFormat, VideoPixelFormat,
};
pub use module::{FlowModule, entry};
pub use node::{
    DisplayPixelFormat, FrameInfo, Hook, Metal4NodeBindings, Metal4NodePass, Metal4NodeTexture, Metal4ShaderNode,
    NodeColorSpace, NodeContext, NodeDescriptor, NodeSpec, NodeTextures, PropertyValue, ScratchFormat, ScratchTexture,
    ShaderNode, VideoPlane,
};
pub use packet::{Packet, SampleTrim};
pub use registry::ComponentRegistry;
pub use source::{HostMediaSource, MediaOpener, MediaSource, MediaSourceFactory};
pub use subtitle::{
    AssEvent, BitmapEvent, BitmapRect, SubtitleDecoder, SubtitleDecoderFactory, SubtitleEventSink, SubtitleKind,
};
pub use video::{
    FrameSink, MAX_OUTPUT_DELAY, VideoDecoder, VideoDecoderConfiguration, VideoDecoderFactory, VideoFrame,
};
pub use {objc2, objc2_metal};
