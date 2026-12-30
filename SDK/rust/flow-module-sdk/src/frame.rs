//! Frame Graph nodes, as flow_module.h's FlowFrameNode carries them, run by Flow's Metal 4 runtime.

use crate::abi::{AbiStruct, drop_context, flow_str, guard, into_context, report, slice};
use crate::error::{ErrorCode, ModuleError};
use crate::host::{Capability, ModuleHost};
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

/// A Frame Graph node: one output frame per input frame, of the same time, unless its runtime lets it raise the frame
/// rate, run by the runtime its subtrait names. Only a node type of `NodeGraph::Frame` makes them; Flow drops one on the main thread once the segment that ran it is
/// released and the GPU finished its frames. Its methods take `&self`, as Flow may call several at once.
pub trait FilterNode: Send + Sync + 'static {
    /// Starts with the module's id and a dot; names the node in Flow's statistics. Entries may share it.
    fn id(&self) -> &str;
}

/// The input frames a `Metal4FilterNode` reads around the current one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct FrameWindow {
    pub before: u32,
    pub after: u32,
}

impl FrameWindow {
    /// Largest `before` and `after`; Flow refuses a node above it.
    pub const MAXIMUM: u32 = FLOW_FRAME_WINDOW_MAX;
    /// Only the current frame.
    pub const SINGLE: Self = Self::new(0, 0);

    pub const fn new(before: u32, after: u32) -> Self {
        Self { before, after }
    }

    /// Fails as Flow does above `MAXIMUM`, for the node `id`.
    pub(crate) fn check(self, id: &str) -> Result<(), ModuleError> {
        if self.before.max(self.after) > Self::MAXIMUM {
            let message = format!("{id} reads more than {} frames before or after", Self::MAXIMUM);
            return Err(ModuleError::failed(message));
        }
        Ok(())
    }
}

/// A node Flow's Metal 4 runtime runs in a Frame Graph segment, with Flow's own (capabilities `FRAME_NODE` and
/// `FRAME_NODE_METAL4`): the segment reads each frame in place, writes the last node's output into IOSurfaces of its
/// pool, and commits and waits for the GPU itself.
pub trait Metal4FilterNode: FilterNode {
    /// Layouts it reads, preferred first; the segment's first node's are what the decoder may output.
    fn pixel_formats(&self) -> Vec<VideoPixelFormat>;
    /// The frames `encode` reads, constant; other than `FrameWindow::SINGLE`, the default, it needs the capability
    /// `FRAME_NODE_WINDOW`.
    fn window(&self) -> FrameWindow {
        FrameWindow::SINGLE
    }
    /// For interpolators: an output at an input frame's time, or with no next frame to go toward, is that input frame,
    /// which Flow returns without `encode`. Applies only if the output's spec is the input's but for `frame_rate`.
    /// Constant, `false` by default; `true` needs the capability `FRAME_NODE_WINDOW`.
    fn passes_input_frames(&self) -> bool {
        false
    }
    /// Any thread but the main one, possibly concurrently; may block; once, as a node belongs to one segment. Compiles
    /// its pipeline states on `device` and returns the spec of its output for `input`, whose layout is in
    /// `pixel_formats`: any size, layout, and color. The `frame_rate` must stay, but with `window().after` above 0 it may
    /// be higher than a known one of `input`: Flow then outputs at that rate. Fail to leave the segment out.
    fn prepare(&self, input: &StreamSpec, device: &ProtocolObject<dyn MTLDevice>) -> Result<StreamSpec, ModuleError>;
    /// Frame Graph task, at most once per output frame, in their order; must not block. Sets its own pipeline states and
    /// argument tables on `encoder` and dispatches, reading `pass.input` or `pass.frame(_)` and writing every plane of
    /// `pass.output`, which depends only on `pass`: what the node keeps between calls is a cache by
    /// `Metal4WindowFrame::index`. Flow orders it after the node before, and its own dispatches that depend on each other
    /// need barriers of their own. The GPU has finished the previous call's work, so the node may write its own shared
    /// buffers and reuse its textures. A panic skips the rest of its work.
    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4FramePass<'_>);
    /// Frame Graph task, once per frame, after `prepare`; must not block: buffers and textures of its own the GPU reads,
    /// made resident for the frame; the same set until the node is dropped. `None` if none.
    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        None
    }
}

/// One output frame of a `Metal4FilterNode`; valid only during `encode`. Plane `i` of a picture's layout is a texture of
/// `MTLPixelFormat` `R8Unorm`, `RG8Unorm`, `R16Unorm`, or `RG16Unorm` by its components and bytes per sample (samples
/// as the layout stores them, e.g. `P010`'s in the high bits).
#[non_exhaustive]
pub struct Metal4FramePass<'a> {
    /// The segment's input frame, or the node before's output, of the spec its `prepare` got: the last one at or before
    /// the output's time, `frame(0).planes`.
    pub input: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Of the spec its `prepare` returned.
    pub output: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Where the output lies from `frame(0)` (0) to `frame(1)` (1), below 1; 0 without a frame rate change or a next
    /// frame.
    pub position: f64,
    window: FrameWindow,
    /// Empty from a Flow without `FRAME_NODE_WINDOW`.
    frames: &'a [*const FlowMetal4WindowFrame],
}

/// An input frame of `Metal4FramePass::frame`.
#[derive(Clone, Copy)]
#[non_exhaustive]
pub struct Metal4WindowFrame<'a> {
    pub planes: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Same index, same frame. Consecutive frames have consecutive ones; a number is skipped at a seek or a gap, and none
    /// returns within a segment. Textures are reused between frames, so never identify a frame by its texture.
    pub index: u64,
}

impl<'a> Metal4FramePass<'a> {
    /// `pass`'s frame for a node of `window`; `None` if Flow left out a texture.
    ///
    /// # Safety
    /// What `pass` points to is Flow's, valid for `'a`.
    unsafe fn new(pass: &FlowMetal4FramePass, window: FrameWindow) -> Option<Self> {
        let count = window.before + 1 + window.after;
        let frames = if pass.window_count == count { unsafe { slice(pass.window, count) } } else { &[] };
        // Checked here, so that `frame` finds every texture.
        for frame in frames {
            unsafe { Metal4WindowFrame::new(*frame) }?;
        }
        Some(Self {
            input: unsafe { planes(pass.input, pass.input_count) }?,
            output: unsafe { planes(pass.output, pass.output_count) }?,
            position: pass.position,
            window,
            frames,
        })
    }

    /// The input frame `offset` frames from the current one, in `-before..=after` of the node's `window`; panics
    /// outside. Past the stream's start or end, a seek, or a gap: the nearest frame on this side, with that frame's
    /// `index`. A node of `FrameWindow::SINGLE` gets the index 0 for every frame from a Flow without `FRAME_NODE_WINDOW`.
    pub fn frame(&self, offset: i32) -> Metal4WindowFrame<'a> {
        let FrameWindow { before, after } = self.window;
        let position = i64::from(offset) + i64::from(before);
        assert!((0..=i64::from(before + after)).contains(&position), "frame {offset} is outside the node's window");
        if self.frames.is_empty() {
            assert!(offset == 0, "no window from Flow");
            return Metal4WindowFrame { planes: self.input, index: 0 };
        }
        unsafe { Metal4WindowFrame::new(self.frames[position as usize]) }.expect("checked in new")
    }
}

impl<'a> Metal4WindowFrame<'a> {
    /// # Safety
    /// `frame` is one of FlowMetal4FramePass.window, or NULL; what it points to is valid for `'a`.
    unsafe fn new(frame: *const FlowMetal4WindowFrame) -> Option<Self> {
        if frame.is_null() {
            return None;
        }
        let frame = unsafe { FlowMetal4WindowFrame::read(frame) };
        Some(Self { planes: unsafe { planes(frame.planes, frame.plane_count) }?, index: frame.index })
    }
}

/// The `count` textures at `list`; `None` if one is missing.
///
/// # Safety
/// `list` points to `count` textures valid for `'a`, or is NULL.
unsafe fn planes<'a>(list: *const FlowMTLTexture, count: u32) -> Option<&'a [&'a ProtocolObject<dyn MTLTexture>]> {
    let list = unsafe { slice(list, count) };
    // Checked: every entry is a texture, which a reference has the layout of.
    (list.len() == count as usize && list.iter().all(|texture| !texture.is_null()))
        .then(|| unsafe { std::slice::from_raw_parts(list.as_ptr().cast(), list.len()) })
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

    fn window(&self) -> FrameWindow {
        (**self).window()
    }

    fn passes_input_frames(&self) -> bool {
        (**self).passes_input_frames()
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
    /// The node's, as Flow read it.
    window: FrameWindow,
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
    let window = node.window();
    let passes_input_frames = node.passes_input_frames();
    // A Flow without it ignores both and would run the node without its window.
    if (window != FrameWindow::SINGLE || passes_input_frames) && !host.supports(Capability::FRAME_NODE_WINDOW) {
        let message = format!("Flow lacks {}", Capability::FRAME_NODE_WINDOW.0);
        return Err(ModuleError::new(ErrorCode::INCOMPATIBLE, message));
    }
    window.check(&id)?;
    let formats: Vec<u32> = node.pixel_formats().iter().map(|format| format.0).collect();
    let interface = FlowMetal4FilterNode {
        pixel_formats: if formats.is_empty() { ptr::null() } else { formats.as_ptr() },
        pixel_format_count: formats.len() as u32,
        prepare: Some(prepare::<N>),
        encode: Some(encode::<N>),
        residency_set: Some(residency_set::<N>),
        frames_before: window.before,
        frames_after: window.after,
        passes_input_frames: passes_input_frames.into(),
        ..FlowMetal4FilterNode::empty()
    };
    let vtable = FlowFrameNode {
        ctx: into_context(FilterNodeBridge { node, window, host }),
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
            let bridge = unsafe { bridge::<N>(ctx) };
            if let Some(pass) = unsafe { Metal4FramePass::new(&flow, bridge.window) } {
                bridge.node.encode(encoder, pass);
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::panic::{AssertUnwindSafe, catch_unwind};

    /// `Metal4FramePass::frame` finds the window's frames by their offset from the current one.
    #[test]
    fn frames_are_read_by_offset() {
        let frames = [7, 7, 8, 10].map(|index| FlowMetal4WindowFrame { index, ..FlowMetal4WindowFrame::empty() });
        let pointers = frames.each_ref().map(ptr::from_ref);
        let flow = FlowMetal4FramePass {
            window: pointers.as_ptr(),
            window_count: 4,
            position: 0.25,
            ..FlowMetal4FramePass::empty()
        };
        let pass = unsafe { Metal4FramePass::new(&flow, FrameWindow::new(1, 2)) }.expect("complete");
        assert_eq!([-1, 0, 1, 2].map(|offset| pass.frame(offset).index), [7, 7, 8, 10]);
        assert_eq!(pass.position, 0.25);
        assert!(catch_unwind(AssertUnwindSafe(|| pass.frame(-2).index)).is_err());
        assert!(catch_unwind(AssertUnwindSafe(|| pass.frame(3).index)).is_err());

        let missing = [pointers[0], ptr::null()];
        let flow = FlowMetal4FramePass { window: missing.as_ptr(), window_count: 2, ..FlowMetal4FramePass::empty() };
        assert!(unsafe { Metal4FramePass::new(&flow, FrameWindow::new(0, 1)) }.is_none());
    }

    /// The pass of a Flow without `frame.node.window`: `FlowMetal4FramePass_r1`, whatever follows it.
    #[test]
    fn older_passes_have_their_input() {
        let flow = FlowMetal4FramePass { size: 40, window_count: 1, position: 0.5, ..FlowMetal4FramePass::empty() };
        let flow = unsafe { FlowMetal4FramePass::read(&flow) };
        let pass = unsafe { Metal4FramePass::new(&flow, FrameWindow::SINGLE) }.expect("complete");
        assert_eq!((pass.position, pass.frame(0).index), (0.0, 0));
    }

    /// A module built with `FlowMetal4FilterNode_r1` has no window, whatever follows its struct.
    #[test]
    fn older_nodes_have_no_window() {
        let node = FlowMetal4FilterNode {
            size: 48,
            frames_before: 7,
            frames_after: 7,
            passes_input_frames: 1,
            ..Default::default()
        };
        let node = unsafe { FlowMetal4FilterNode::read(&node) };
        assert_eq!((node.frames_before, node.frames_after, node.passes_input_frames), (0, 0, 0));
    }
}
