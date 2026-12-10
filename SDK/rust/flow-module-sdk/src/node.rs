//! Display Graph nodes, as flow_module.h's FlowDisplayNode carries them, run by Flow's Metal 4 runtime.

use crate::abi::{AbiStruct, bytes, drop_context, guard, into_context, report, slice};
use crate::error::ModuleError;
use crate::host::ModuleHost;
use crate::media::PixelSize;
use flow_module_sdk_sys::*;
use objc2::runtime::ProtocolObject;
use objc2_metal::{MTL4ComputeCommandEncoder, MTLDevice, MTLPixelFormat, MTLResidencySet, MTLTexture};
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::ptr;

/// A plane of the decoded picture, by the kind of samples it holds (mpv `LUMA`, `CHROMA`, `ALPHA`, `RGB`, `XYZ`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum VideoPlane {
    Luma,
    /// Cb and Cr in one texture.
    Chroma,
    Alpha,
    Rgb,
    Xyz,
}

/// Where in the display pipeline a node runs (mpv's hooks); the picture at it is the node's input.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Hook {
    /// One decoded plane.
    Plane(VideoPlane),
    /// One plane at luma size, after chroma upsampling: only `Chroma` and `Alpha`.
    PlaneScaled(VideoPlane),
    Native,
    Main,
    Linear,
    Sigmoid,
    /// mpv `PREKERNEL`: right before the scaler, in its light.
    PreKernel,
    /// The scaler: at most one node runs here, and writes `NodeContext::scaled_size`.
    Scale,
    /// mpv `POSTKERNEL`: right after the scaler, at the output size.
    PostKernel,
    Scaled,
    Tonemap,
    Output,
    Overlay,
    Dither,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NodeColorSpace {
    YCbCr,
    NonlinearRgb,
    LinearRgb,
}

/// Format of a texture a node reads or writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DisplayPixelFormat {
    Bgra8Unorm,
    Rgb10a2Unorm,
    Bgr10a2Unorm,
    Rgba16Float,
}

impl DisplayPixelFormat {
    pub fn metal(self) -> MTLPixelFormat {
        match self {
            Self::Bgra8Unorm => MTLPixelFormat::BGRA8Unorm,
            Self::Rgb10a2Unorm => MTLPixelFormat::RGB10A2Unorm,
            Self::Bgr10a2Unorm => MTLPixelFormat::BGR10A2Unorm,
            Self::Rgba16Float => MTLPixelFormat::RGBA16Float,
        }
    }
}

/// What a node is and where it runs; constant. Textures are named as in mpv (`MAIN`, `NATIVE`, `LUMA`, …), or as a node
/// saved them; names are shared by every node, the user's shaders' too.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NodeDescriptor {
    /// Unique among the module's nodes, under its id; names the node in Flow's statistics.
    pub id: String,
    pub hook: Hook,
    /// Each output pixel depends only on the same input pixel, at the same size.
    pub is_pointwise: bool,
    /// `false` for a node that reads only `bindings`; its input may then hold another texture.
    pub reads_input: bool,
    /// The color space it needs; `None` takes whatever its hook has. A hook in another space leaves the node out.
    pub color_space: Option<NodeColorSpace>,
    /// Number of quality levels (`ShaderNode::set_quality`), at least 1.
    pub quality_levels: u32,
    /// Properties `configure` reads from `NodeContext::properties`; Flow configures again when one changes.
    pub properties: Vec<String>,
    /// Textures it reads besides its input (mpv `BIND`), in `Metal4NodePass::bindings`' order; Flow leaves the node
    /// out while one is not available.
    pub bindings: Vec<String>,
    /// Writes its output under this name for later nodes to bind (mpv `SAVE`), leaving the picture at its hook as it
    /// was, at any size; `None` replaces the picture.
    pub saved_texture: Option<String>,
}

impl NodeDescriptor {
    /// A node that reads its input and replaces the picture, with one quality level; set the other fields with
    /// `NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(id, Hook::Main) }`.
    pub fn new(id: impl Into<String>, hook: Hook) -> Self {
        Self {
            id: id.into(),
            hook,
            is_pointwise: false,
            reads_input: true,
            color_space: None,
            quality_levels: 1,
            properties: Vec::new(),
            bindings: Vec::new(),
            saved_texture: None,
        }
    }
}

/// A node's input or output texture.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NodeSpec {
    pub size: PixelSize,
    pub pixel_format: DisplayPixelFormat,
    /// Where its samples sit relative to the source's, as a fraction of the picture (mpv `NAME_off` in texels).
    pub offset: [f64; 2],
}

/// What a node's pass writes (`ShaderNode::configure`).
#[derive(Debug, Clone, PartialEq)]
pub struct NodeTextures {
    pub output: NodeSpec,
    /// Textures Flow makes for the pass alone, e.g. between its dispatches (`Metal4NodePass::scratch`).
    pub scratch: Vec<ScratchTexture>,
}

/// A texture of a node's own within its pass: private, shader read and write. Its memory holds other textures outside
/// the pass, so its contents are undefined when the pass starts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ScratchTexture {
    pub size: PixelSize,
    pub format: ScratchFormat,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ScratchFormat {
    R16Float,
    Rg16Float,
    Rgba16Float,
    R32Float,
    Rg32Float,
    Rgba32Float,
}

impl ScratchFormat {
    pub fn metal(self) -> MTLPixelFormat {
        match self {
            Self::R16Float => MTLPixelFormat::R16Float,
            Self::Rg16Float => MTLPixelFormat::RG16Float,
            Self::Rgba16Float => MTLPixelFormat::RGBA16Float,
            Self::R32Float => MTLPixelFormat::R32Float,
            Self::Rg32Float => MTLPixelFormat::RG32Float,
            Self::Rgba32Float => MTLPixelFormat::RGBA32Float,
        }
    }
}

/// A Property's value as JSON, as Flow's MCP server shows it: times in seconds, sizes `{width, height}`.
#[derive(Debug, Clone, PartialEq)]
pub enum PropertyValue {
    Null,
    Bool(bool),
    Int(i64),
    Double(f64),
    String(String),
    Array(Vec<Self>),
    Object(BTreeMap<String, Self>),
}

impl PropertyValue {
    /// A number as `f64`, an `Int` too: a whole `Double` may arrive as an `Int`.
    pub fn as_f64(&self) -> Option<f64> {
        match *self {
            Self::Int(value) => Some(value as f64),
            Self::Double(value) => Some(value),
            _ => None,
        }
    }
}

/// What `ShaderNode::configure` knows of the graph.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeContext {
    pub hook: Hook,
    /// The video's size in the output, in the stored picture's orientation: what `Hook::Scale` resamples to.
    pub scaled_size: PixelSize,
    /// Values of `NodeDescriptor::properties`; a Property not registered is missing.
    pub properties: BTreeMap<String, PropertyValue>,
    /// At `Hook::Tonemap`: the brightest light of the picture in cd/m²; `None` elsewhere.
    pub source_peak: Option<f64>,
    /// At `Hook::Tonemap`: the target peak in cd/m²; `None` for `Metal4NodePass::headroom` times SDR white.
    pub target_peak: Option<f64>,
    /// The textures of `NodeDescriptor::bindings`, by name.
    pub bindings: BTreeMap<String, NodeSpec>,
}

/// A Display Graph node: one pass of GPU work at its hook, run by the runtime its subtrait names. A pass of several
/// dispatches is one node, its intermediate textures scratch textures; nodes at other hooks share textures by
/// `saved_texture` and `bindings`. Its methods take `&self`, as Flow may call several at once.
pub trait ShaderNode: Send + Sync + 'static {
    /// Read once, at registration.
    fn descriptor(&self) -> NodeDescriptor;
    /// Main thread, each time the graph compiles, possibly while the Render thread encodes the node: the output for
    /// `input`, e.g. twice its size to upscale (from `Hook::Scale` on, only `scaled_size`), and the scratch textures its
    /// pass uses. Fail to leave the node out of this plan, e.g. when `context.scaled_size` needs no upscaling; check
    /// here what needs no device, such as the shader library in `ModuleHost::resources_directory`.
    fn configure(&self, input: &NodeSpec, context: &NodeContext) -> Result<NodeTextures, ModuleError>;
    /// Render thread, between two frames: the level to run at, 0 the highest, below `quality_levels`; levels keep the
    /// output. Must not block or allocate.
    fn set_quality(&self, _level: u32) {}
}

/// A node Flow's Metal 4 runtime runs alone in its pass (`ComponentRegistry::register_display_node`, capabilities
/// `DISPLAY_NODE` and `DISPLAY_NODE_METAL4`). Flow drops it on the main thread, after the module was deactivated and
/// the GPU finished every frame that ran it; until then it may be called after `deactivate`.
pub trait Metal4ShaderNode: ShaderNode {
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: make
    /// and cache pipeline states for `device`, thread-safely. Fail to leave the node out of later plans.
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError>;
    /// Render thread, once per frame; must not block or allocate. Sets its own pipeline state and argument table on
    /// `encoder`, dispatches, reads `pass.input` (only with `reads_input`) and writes all of `pass.output`. Flow orders
    /// the pass after those that write what it reads, or read or write what it writes, among the plan's textures and its
    /// scratch textures; other passes may run meanwhile, so a resource of its own that several of its dispatches write
    /// needs a barrier of its own, as does a dispatch that reads what an earlier one wrote. `configure` may run
    /// meanwhile on the main thread. A panic skips the rest of the pass.
    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>);
    /// Main thread, after `prepare`: buffers and textures of its own the GPU uses, made resident for each frame that
    /// runs the node; keep it until the node is dropped. `None` if none.
    fn residency_set(&self) -> Option<&ProtocolObject<dyn MTLResidencySet>> {
        None
    }
}

/// A texture a node binds.
#[derive(Clone, Copy)]
pub struct Metal4NodeTexture<'a> {
    pub texture: &'a ProtocolObject<dyn MTLTexture>,
    /// Where its samples sit relative to the source's (`NodeSpec::offset`).
    pub offset: [f64; 2],
    /// Scales its samples to normalized code values (mpv `NAME_mul`): above 1 for a decoded plane whose samples hold
    /// fewer bits than its format, else 1.
    pub multiplier: f32,
}

/// The textures of `NodeDescriptor::bindings` in one frame, in its order; reading them allocates nothing.
#[derive(Clone, Copy)]
pub struct Metal4NodeBindings<'a>(&'a [*const FlowMetal4NodeTexture]);

impl<'a> Metal4NodeBindings<'a> {
    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn get(&self, index: usize) -> Option<Metal4NodeTexture<'a>> {
        (index < self.len()).then(|| self.texture(index))
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = Metal4NodeTexture<'a>> + 'a {
        let bindings = *self;
        (0..bindings.len()).map(move |index| bindings.texture(index))
    }

    /// The binding at `index`, below `len`.
    fn texture(&self, index: usize) -> Metal4NodeTexture<'a> {
        // Metal4NodePass::new checked every entry and its texture.
        let binding = unsafe { FlowMetal4NodeTexture::read(self.0[index]) };
        Metal4NodeTexture {
            texture: unsafe { &*binding.texture.cast() },
            offset: [binding.offset_x, binding.offset_y],
            multiplier: binding.multiplier,
        }
    }
}

/// This frame's `FlowFrameInfo` (`Shaders/Include/Flow/ShaderABI.h` of Flow's SDK), as Flow gave it.
#[derive(Clone, Copy)]
pub struct FrameInfo<'a>(&'a [u8]);

impl FrameInfo<'_> {
    /// Bytes of `FlowFrameInfo` in this SDK's `ShaderABI.h`: what `store` writes.
    pub const LENGTH: usize = 48;

    /// Writes `LENGTH` bytes at the start of `target`: what Flow gave, zero past it when Flow is older than the SDK.
    /// Panics if `target` is shorter.
    pub fn store(&self, target: &mut [u8]) {
        let target = &mut target[..Self::LENGTH];
        let count = self.0.len().min(Self::LENGTH);
        target[..count].copy_from_slice(&self.0[..count]);
        target[count..].fill(0);
    }
}

/// One frame of a node's pass; valid only during `Metal4ShaderNode::encode`.
pub struct Metal4NodePass<'a> {
    /// The picture at its hook. Without `NodeDescriptor::reads_input`, its memory may hold another texture: do not
    /// bind it.
    pub input: Metal4NodeTexture<'a>,
    /// The textures of `NodeDescriptor::bindings`, in its order.
    pub bindings: Metal4NodeBindings<'a>,
    /// The textures of `NodeTextures::scratch`, in its order.
    pub scratch: &'a [&'a ProtocolObject<dyn MTLTexture>],
    /// Its `NodeSpec` size, or the drawable when the node runs last, which may then differ while the window resizes.
    pub output: &'a ProtocolObject<dyn MTLTexture>,
    /// Shared memory the GPU reads only for this frame; bind it at `uniform_address`.
    pub uniforms: &'a mut [u8],
    pub uniform_address: u64,
    /// The display's EDR headroom: a `Hook::Tonemap` node without `NodeContext::target_peak` maps to it times SDR
    /// white.
    pub headroom: f64,
    /// Write it into `uniforms` for shaders that read `FlowFrameInfo`: `pass.frame_info.store(pass.uniforms)`.
    pub frame_info: FrameInfo<'a>,
}

impl<'a> Metal4NodePass<'a> {
    /// `pass`'s frame; `None` if Flow left out a texture.
    ///
    /// # Safety
    /// What `pass` points to is Flow's, valid for `'a`.
    unsafe fn new(pass: &FlowMetal4NodePass) -> Option<Self> {
        let texture = |raw: FlowMTLTexture| unsafe { raw.cast::<ProtocolObject<dyn MTLTexture>>().as_ref() };
        let bindings = unsafe { slice(pass.bindings, pass.binding_count) };
        let bound = |binding: &*const FlowMetal4NodeTexture| {
            !binding.is_null() && !unsafe { FlowMetal4NodeTexture::read(*binding) }.texture.is_null()
        };
        let scratch = unsafe { slice(pass.scratch, pass.scratch_count) };
        if bindings.len() != pass.binding_count as usize
            || scratch.len() != pass.scratch_count as usize
            || !bindings.iter().all(bound)
            || scratch.iter().any(|texture| texture.is_null())
        {
            return None;
        }
        let uniforms = if pass.uniforms.is_null() {
            &mut []
        } else {
            unsafe { std::slice::from_raw_parts_mut(pass.uniforms.cast::<u8>(), pass.uniform_length as usize) }
        };
        Some(Self {
            input: Metal4NodeTexture {
                texture: texture(pass.input)?,
                offset: [pass.input_offset_x, pass.input_offset_y],
                multiplier: pass.input_multiplier,
            },
            bindings: Metal4NodeBindings(bindings),
            // Checked above: every entry is a texture, which a reference has the layout of.
            scratch: unsafe { std::slice::from_raw_parts(scratch.as_ptr().cast(), scratch.len()) },
            output: texture(pass.output)?,
            uniforms,
            uniform_address: pass.uniform_address,
            headroom: pass.headroom,
            frame_info: FrameInfo(unsafe { slice(pass.frame_info.cast::<u8>(), pass.frame_info_length) }),
        })
    }
}

// MARK: ABI

const HOOKS: [(&str, Hook); 19] = [
    ("plane(luma)", Hook::Plane(VideoPlane::Luma)),
    ("plane(chroma)", Hook::Plane(VideoPlane::Chroma)),
    ("plane(alpha)", Hook::Plane(VideoPlane::Alpha)),
    ("plane(rgb)", Hook::Plane(VideoPlane::Rgb)),
    ("plane(xyz)", Hook::Plane(VideoPlane::Xyz)),
    ("plane-scaled(chroma)", Hook::PlaneScaled(VideoPlane::Chroma)),
    ("plane-scaled(alpha)", Hook::PlaneScaled(VideoPlane::Alpha)),
    ("native", Hook::Native),
    ("main", Hook::Main),
    ("linear", Hook::Linear),
    ("sigmoid", Hook::Sigmoid),
    ("pre-kernel", Hook::PreKernel),
    ("scale", Hook::Scale),
    ("post-kernel", Hook::PostKernel),
    ("scaled", Hook::Scaled),
    ("tonemap", Hook::Tonemap),
    ("output", Hook::Output),
    ("overlay", Hook::Overlay),
    ("dither", Hook::Dither),
];

impl Hook {
    /// Its name in flow_module.h; `None` for a hook Flow does not run nodes at, e.g. `PlaneScaled(Luma)`.
    pub(crate) fn abi_name(self) -> Option<&'static str> {
        HOOKS.iter().find(|(_, hook)| *hook == self).map(|(name, _)| *name)
    }

    pub(crate) fn from_abi_name(name: &str) -> Option<Self> {
        HOOKS.iter().find(|(known, _)| *known == name).map(|(_, hook)| *hook)
    }
}

impl NodeColorSpace {
    pub(crate) fn abi_name(self) -> &'static str {
        match self {
            Self::YCbCr => "yCbCr",
            Self::NonlinearRgb => "nonlinearRGB",
            Self::LinearRgb => "linearRGB",
        }
    }
}

impl DisplayPixelFormat {
    const ALL: [Self; 4] = [Self::Bgra8Unorm, Self::Rgb10a2Unorm, Self::Bgr10a2Unorm, Self::Rgba16Float];

    /// FLOW_DISPLAY_FORMAT_*.
    pub(crate) fn raw(self) -> i32 {
        match self {
            Self::Bgra8Unorm => FLOW_DISPLAY_FORMAT_BGRA8,
            Self::Rgb10a2Unorm => FLOW_DISPLAY_FORMAT_RGB10A2,
            Self::Bgr10a2Unorm => FLOW_DISPLAY_FORMAT_BGR10A2,
            Self::Rgba16Float => FLOW_DISPLAY_FORMAT_RGBA16F,
        }
    }

    pub(crate) fn from_raw(raw: i64) -> Option<Self> {
        Self::ALL.into_iter().find(|format| i64::from(format.raw()) == raw)
    }
}

impl ScratchFormat {
    /// FLOW_SCRATCH_FORMAT_*.
    fn raw(self) -> i32 {
        match self {
            Self::R16Float => FLOW_SCRATCH_FORMAT_R16F,
            Self::Rg16Float => FLOW_SCRATCH_FORMAT_RG16F,
            Self::Rgba16Float => FLOW_SCRATCH_FORMAT_RGBA16F,
            Self::R32Float => FLOW_SCRATCH_FORMAT_R32F,
            Self::Rg32Float => FLOW_SCRATCH_FORMAT_RG32F,
            Self::Rgba32Float => FLOW_SCRATCH_FORMAT_RGBA32F,
        }
    }
}

impl NodeSpec {
    fn from_flow(spec: FlowNodeSpec) -> Result<Self, ModuleError> {
        if spec.width <= 0 || spec.height <= 0 {
            return Err(ModuleError::failed(format!("size {} × {}", spec.width, spec.height)));
        }
        let pixel_format = DisplayPixelFormat::from_raw(spec.pixel_format.into())
            .ok_or_else(|| ModuleError::failed(format!("pixel format {}", spec.pixel_format)))?;
        Ok(Self {
            size: PixelSize { width: spec.width, height: spec.height },
            pixel_format,
            offset: [spec.offset_x, spec.offset_y],
        })
    }

    fn flow(&self) -> FlowNodeSpec {
        FlowNodeSpec {
            width: self.size.width,
            height: self.size.height,
            pixel_format: self.pixel_format.raw(),
            offset_x: self.offset[0],
            offset_y: self.offset[1],
            ..FlowNodeSpec::empty()
        }
    }
}

impl NodeTextures {
    /// Fills `textures` as configure does; fails for more scratch textures than it has room for.
    ///
    /// # Safety
    /// `textures` is Flow's, with its `output` and `scratch_capacity` scratch textures.
    unsafe fn write(&self, textures: *mut FlowNodeTextures) -> Result<(), ModuleError> {
        let mut flow = unsafe { FlowNodeTextures::read(textures) };
        if self.scratch.len() > flow.scratch_capacity as usize {
            return Err(ModuleError::failed(format!(
                "{} scratch textures, Flow takes {}",
                self.scratch.len(),
                flow.scratch_capacity
            )));
        }
        if flow.output.is_null() {
            return Err(ModuleError::failed("no output"));
        }
        unsafe { self.output.flow().write(flow.output) };
        let slots = unsafe { slice(flow.scratch, self.scratch.len()) };
        for (index, texture) in self.scratch.iter().enumerate() {
            let slot = slots.get(index).copied().unwrap_or(ptr::null_mut());
            if slot.is_null() {
                return Err(ModuleError::failed(format!("no scratch texture {index}")));
            }
            let flow_texture = FlowScratchTexture {
                width: texture.size.width,
                height: texture.size.height,
                format: texture.format.raw(),
                ..FlowScratchTexture::empty()
            };
            unsafe { flow_texture.write(slot) };
        }
        flow.scratch_count = self.scratch.len() as u32;
        unsafe { flow.write(textures) };
        Ok(())
    }
}

/// FLOW_RUNTIME_METAL4.
pub(crate) fn metal4_runtime() -> FlowStr {
    FlowStr { data: FLOW_RUNTIME_METAL4.as_ptr(), length: FLOW_RUNTIME_METAL4.count_bytes() as u64 }
}

// MARK: Bridges

struct ShaderNodeBridge<N> {
    node: N,
    host: ModuleHost,
}

/// The node's FlowDisplayNode, without the `runtime`, `descriptor`, and `runtime_interface` that are read only at
/// registration.
pub(crate) fn display_node_vtable<N: Metal4ShaderNode>(
    node: N,
    host: ModuleHost,
    quality_levels: u32,
) -> FlowDisplayNode {
    unsafe extern "C" fn configure<N: Metal4ShaderNode>(
        ctx: *mut c_void,
        input: *const FlowNodeSpec,
        context: FlowStr,
        textures: *mut FlowNodeTextures,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<N>(ctx) };
        report(&bridge.host, error, || {
            if input.is_null() || textures.is_null() {
                return Err(ModuleError::failed("no input or textures"));
            }
            let input = NodeSpec::from_flow(unsafe { FlowNodeSpec::read(input) })?;
            let context = NodeContext::from_json(unsafe { bytes(context) })?;
            unsafe { bridge.node.configure(&input, &context)?.write(textures) }?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn set_quality<N: Metal4ShaderNode>(ctx: *mut c_void, level: i32) {
        guard((), || unsafe { bridge::<N>(ctx) }.node.set_quality(level.max(0) as u32));
    }
    FlowDisplayNode {
        ctx: into_context(ShaderNodeBridge { node, host }),
        configure: Some(configure::<N>),
        set_quality: if quality_levels > 1 { Some(set_quality::<N>) } else { None },
        destroy: Some(drop_context::<ShaderNodeBridge<N>>),
        ..FlowDisplayNode::empty()
    }
}

/// FlowDisplayNode.runtime_interface of `N`'s nodes, which Flow copies at registration.
pub(crate) fn metal4_vtable<N: Metal4ShaderNode>() -> FlowMetal4Node {
    unsafe extern "C" fn prepare<N: Metal4ShaderNode>(
        ctx: *mut c_void,
        device: FlowMTLDevice,
        error: *mut FlowError,
    ) -> i32 {
        let bridge = unsafe { bridge::<N>(ctx) };
        report(&bridge.host, error, || {
            let device = unsafe { device.cast::<ProtocolObject<dyn MTLDevice>>().as_ref() }
                .ok_or_else(|| ModuleError::failed("no device"))?;
            bridge.node.prepare(device)?;
            Ok(FLOW_OK)
        })
    }
    unsafe extern "C" fn encode<N: Metal4ShaderNode>(
        ctx: *mut c_void,
        encoder: FlowMTL4ComputeCommandEncoder,
        pass: *const FlowMetal4NodePass,
    ) {
        guard((), || {
            let encoder = unsafe { encoder.cast::<ProtocolObject<dyn MTL4ComputeCommandEncoder>>().as_ref() };
            if let (Some(encoder), false) = (encoder, pass.is_null()) {
                let flow = unsafe { FlowMetal4NodePass::read(pass) };
                if let Some(pass) = unsafe { Metal4NodePass::new(&flow) } {
                    unsafe { bridge::<N>(ctx) }.node.encode(encoder, pass);
                }
            }
        });
    }
    unsafe extern "C" fn residency_set<N: Metal4ShaderNode>(ctx: *mut c_void) -> FlowMTLResidencySet {
        guard(ptr::null_mut(), || {
            let set = unsafe { bridge::<N>(ctx) }.node.residency_set();
            set.map_or(ptr::null_mut(), |set| ptr::from_ref(set).cast_mut().cast())
        })
    }
    FlowMetal4Node {
        prepare: Some(prepare::<N>),
        encode: Some(encode::<N>),
        residency_set: Some(residency_set::<N>),
        ..FlowMetal4Node::empty()
    }
}

/// # Safety
/// `ctx` is the bridge's.
unsafe fn bridge<'a, N>(ctx: *mut c_void) -> &'a ShaderNodeBridge<N> {
    unsafe { &*ctx.cast::<ShaderNodeBridge<N>>() }
}
