//! Frame Graph nodes, as flow_module.h's FlowFrameNode carries them, run by Flow's Metal 4 runtime.

use crate::abi::{AbiStruct, drop_context, flow_str, guard, into_context, report, slice};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::{ColorInfo, PixelSize, Rational, VideoPixelFormat};
use crate::node::metal4_runtime;
use crate::registry::ComponentVTable;
use flow_module_sdk_sys::*;
use objc2::runtime::ProtocolObject;
use objc2_metal::{MTL4ComputeCommandEncoder, MTLDevice, MTLResidencySet, MTLTexture};
use std::ffi::c_void;
use std::ptr;

/// The frames of a stream, which a Frame Graph node reads or writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct StreamSpec {
    /// In stored orientation.
    pub size: PixelSize,
    pub pixel_format: VideoPixelFormat,
    pub color: ColorInfo,
    /// Nominal frames per second; `None` if unknown or variable.
    pub frame_rate: Option<Rational>,
}

/// A Frame Graph node: one output frame per input frame, of the same time, run by the runtime its subtrait names. Only
/// a node type of `NodeGraph::Frame` makes them; Flow drops one on the main thread once the segment that ran it is
/// released and the GPU finished its frames. Its methods take `&self`, as Flow may call several at once.
pub trait FilterNode: Send + Sync + 'static {
    /// Starts with the module's id and a dot; names the node in Flow's statistics. Entries may share it.
    fn id(&self) -> &str;
}

/// A node Flow's Metal 4 runtime runs in a Frame Graph segment, with Flow's own (capabilities `FRAME_NODE` and
/// `FRAME_NODE_METAL4`): the segment reads each frame in place, writes the last node's output into IOSurfaces of its
/// pool, and commits and waits for the GPU itself.
pub trait Metal4FilterNode: FilterNode {
    /// Layouts it reads, preferred first; the segment's first node's are what the decoder may output.
    fn pixel_formats(&self) -> Vec<VideoPixelFormat>;
    /// Any thread but the main one, possibly concurrently; may block; once per segment. Compiles its pipeline states on
    /// `device` and returns the spec of its output for `input`, whose layout is in `pixel_formats`: any size, layout,
    /// and color, the same `frame_rate`. Fail to leave the segment out.
    fn prepare(&self, input: &StreamSpec, device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError>;
    /// Frame Graph task, once per frame, one frame at a time; must not block. Sets its own pipeline states and argument
    /// tables on `encoder` and dispatches, reading `pass.input` and writing every plane of `pass.output`; Flow orders it
    /// after the node before, and its own dispatches that depend on each other need barriers of their own. A panic
    /// skips the rest of its work.
    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4FramePass<'_>);
    /// Frame Graph task, once per frame, after `prepare`; must not block: buffers and textures of its own the GPU reads,
    /// made resident for the frame; the same set until the node is dropped. `None` if none.
    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        None
    }
}

/// One frame of a `Metal4FilterNode`; valid only during `encode`. Plane `i` of a picture's layout is a texture of
/// `MTLPixelFormat` `R8Unorm`, `RG8Unorm`, `R16Unorm`, or `RG16Unorm` by its components and bytes per sample (samples
/// as the layout stores them, e.g. `P010`'s in the high bits).
pub struct Metal4FramePass<'a> {
    /// The segment's input frame, or the node before's output, of the spec its `prepare` got.
    pub input: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Of the spec its `prepare` returned.
    pub output: &'a [&'a ProtocolObject<dyn MTLTexture>],
}

impl<'a> Metal4FramePass<'a> {
    /// `pass`'s frame; `None` if Flow left out a texture.
    ///
    /// # Safety
    /// What `pass` points to is Flow's, valid for `'a`.
    unsafe fn new(pass: &FlowMetal4FramePass) -> Option<Self> {
        let planes = |list: *const FlowMTLTexture, count: u32| -> Option<&'a [&'a ProtocolObject<dyn MTLTexture>]> {
            let list = unsafe { slice(list, count) };
            // Checked: every entry is a texture, which a reference has the layout of.
            (list.len() == count as usize && list.iter().all(|texture| !texture.is_null()))
                .then(|| unsafe { std::slice::from_raw_parts(list.as_ptr().cast(), list.len()) })
        };
        Some(Self { input: planes(pass.input, pass.input_count)?, output: planes(pass.output, pass.output_count)? })
    }
}

/// What `NodeType::make` returns.
impl FilterNode for Box<dyn Metal4FilterNode> {
    fn id(&self) -> &str {
        (**self).id()
    }
}

impl Metal4FilterNode for Box<dyn Metal4FilterNode> {
    fn pixel_formats(&self) -> Vec<VideoPixelFormat> {
        (**self).pixel_formats()
    }

    fn prepare(&self, input: &StreamSpec, device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError> {
        (**self).prepare(input, device)
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4FramePass<'_>) {
        (**self).encode(encoder, pass);
    }

    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        (**self).residency_set()
    }
}

// MARK: ABI

impl StreamSpec {
    pub(crate) fn from_flow(spec: &FlowStreamSpec) -> Self {
        let rate = spec.frame_rate_numerator > 0 && spec.frame_rate_denominator > 0;
        Self {
            size: PixelSize { width: spec.width, height: spec.height },
            pixel_format: VideoPixelFormat(spec.pixel_format),
            color: ColorInfo::from_raw(
                spec.color_primaries,
                spec.color_transfer,
                spec.color_matrix,
                spec.color_range,
                spec.chroma_location,
            ),
            frame_rate: rate.then(|| Rational::new(spec.frame_rate_numerator, spec.frame_rate_denominator)),
        }
    }

    /// `spec` with its fields, the others kept.
    pub(crate) fn flow(&self, spec: FlowStreamSpec) -> FlowStreamSpec {
        let rate = self.frame_rate.unwrap_or(Rational::new(0, 0));
        FlowStreamSpec {
            width: self.size.width,
            height: self.size.height,
            pixel_format: self.pixel_format.0,
            frame_rate_numerator: rate.numerator,
            frame_rate_denominator: rate.denominator,
            color_primaries: self.color.primaries,
            color_transfer: self.color.transfer,
            color_matrix: self.color.matrix,
            color_range: self.color.raw_range(),
            chroma_location: self.color.raw_chroma_location(),
            ..spec
        }
    }
}

// MARK: Bridge

struct FilterNodeBridge<N> {
    node: N,
    host: ModuleHost,
}

/// Passes `node` to Flow through `pass`, `FlowNodeSink.add_frame_node`, which takes its id and copies it; on an error
/// the module keeps it, so it is destroyed here.
pub(crate) fn pass_filter_node<N: Metal4FilterNode>(
    node: N,
    host: ModuleHost,
    pass: impl FnOnce(FlowStr, *const FlowFrameNode, *mut FlowError) -> i32,
) -> Result<(), ModuleError> {
    let id = node.id().to_owned();
    let formats: Vec<u32> = node.pixel_formats().iter().map(|format| format.0).collect();
    let interface = FlowMetal4FilterNode {
        pixel_formats: if formats.is_empty() { ptr::null() } else { formats.as_ptr() },
        pixel_format_count: formats.len() as u32,
        prepare: Some(prepare::<N>),
        encode: Some(encode::<N>),
        residency_set: Some(residency_set::<N>),
        ..FlowMetal4FilterNode::empty()
    };
    let vtable = FlowFrameNode {
        ctx: into_context(FilterNodeBridge { node, host }),
        runtime: metal4_runtime(),
        runtime_interface: ptr::from_ref(&interface).cast(),
        destroy: Some(drop_context::<FilterNodeBridge<N>>),
        ..FlowFrameNode::empty()
    };
    let result = host.check(|error| pass(flow_str(&id), &vtable, error));
    if result.is_err() {
        vtable.destroy();
    }
    result
}

unsafe extern "C" fn prepare<N: Metal4FilterNode>(
    ctx: *mut c_void,
    input: *const FlowStreamSpec,
    device: FlowMTLDevice,
    output: *mut FlowStreamSpec,
    error: *mut FlowError,
) -> i32 {
    let bridge = unsafe { bridge::<N>(ctx) };
    report(&bridge.host, error, || {
        let device = unsafe { device.cast::<ProtocolObject<dyn MTLDevice>>().as_ref() };
        let (Some(device), false, false) = (device, input.is_null(), output.is_null()) else {
            return Err(ModuleError::failed("no input, device, or output"));
        };
        let spec = bridge.node.prepare(&StreamSpec::from_flow(&unsafe { FlowStreamSpec::read(input) }), device)?;
        unsafe { spec.flow(FlowStreamSpec::read(output)).write(output) };
        Ok(FLOW_OK)
    })
}

unsafe extern "C" fn encode<N: Metal4FilterNode>(
    ctx: *mut c_void,
    encoder: FlowMTL4ComputeCommandEncoder,
    pass: *const FlowMetal4FramePass,
) {
    guard((), || {
        let encoder = unsafe { encoder.cast::<ProtocolObject<dyn MTL4ComputeCommandEncoder>>().as_ref() };
        if let (Some(encoder), false) = (encoder, pass.is_null()) {
            let flow = unsafe { FlowMetal4FramePass::read(pass) };
            if let Some(pass) = unsafe { Metal4FramePass::new(&flow) } {
                unsafe { bridge::<N>(ctx) }.node.encode(encoder, pass);
            }
        }
    });
}

unsafe extern "C" fn residency_set<N: Metal4FilterNode>(ctx: *mut c_void) -> FlowMTLResidencySet {
    guard(ptr::null_mut(), || {
        let set = unsafe { bridge::<N>(ctx) }.node.residency_set();
        set.map_or(ptr::null_mut(), |set| ptr::from_ref(set).cast_mut().cast())
    })
}

/// # Safety
/// `ctx` is the bridge's.
unsafe fn bridge<'a, N>(ctx: *mut c_void) -> &'a FilterNodeBridge<N> {
    unsafe { &*ctx.cast::<FilterNodeBridge<N>>() }
}
